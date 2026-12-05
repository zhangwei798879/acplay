import AVFoundation
import VideoToolbox
import Combine

/// 一次串流会话：chiaki 会话 + 视频解码 + 音频 + 手柄 + 每秒统计。
@MainActor
final class StreamSession: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case streaming
        case reconnecting(attempt: Int)
        /// 刚退出就重进时主机还没释放上一次连接，等一会儿再连
        case waitingForRelease(attempt: Int)
        case ended(message: String, isError: Bool)
    }

    static let maxReconnects = 3
    static let maxReleaseWaits = 8            // 每 2 秒一次 + 握手，最多约 25 秒
    static let releaseWindow: TimeInterval = 30
    /// 本 App 最近一次在各主机上结束串流的时间（只记真正连上过的会话）
    private static var lastEnded: [String: Date] = [:]

    /// 刚由本 App 唤醒：PS4 刚醒来会先回"正被使用"，几秒后才接受串流（店里 2 号机实测），按刚断开处理
    static func markJustWoke(_ id: String) { lastEnded[id] = Date() }

    /// "正被使用"且是本 App 刚在这台主机上结束过串流（或刚唤醒） → 多半是主机还没释放，等一下再连；
    /// 否则（比如手机正在用）直接告诉用户
    nonisolated static func shouldWaitForRelease(reason: Int, lastEnded: Date?, now: Date, attempt: Int) -> Bool {
        guard reason == AP_QUIT_IN_USE, attempt < maxReleaseWaits, let lastEnded else { return false }
        return now.timeIntervalSince(lastEnded) < releaseWindow
    }

    struct Overlay {
        var resolution = "-"
        var fps = 0
        var bitrateMbps = 0.0
        var rttMs = 0.0
        var packetLossPercent = 0.0
        var framesLost = 0
        var decodeMs = 0.0
        var controller = String(localized: "未连接")
        var rumble = "-"
    }

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var overlay = Overlay()
    /// 串流中菜单（说明书第 5 节）；打开时手柄输入不发给主机
    @Published var menuOpen = false {
        didSet { controller.paused = menuOpen }
    }
    /// 短暂提示（网络变差等），几秒后自动消失
    @Published private(set) var notice: String?
    /// 主机上正在运行的游戏（发现回应里的 running-app-titleid），每 10 秒查一次
    @Published private(set) var game: CurrentGame?
    /// 延迟测试用：手柄上有任何键按下（或扳机过半）时为 true，界面据此亮白块
    @Published private(set) var inputActive = false
    /// 当前生效的按键映射：这个游戏的 > 主机通用的 > 默认
    @Published private(set) var mapping = ButtonMapping.default

    struct CurrentGame: Equatable {
        var titleID: String
        var name: String
    }

    let displayLayer = AVSampleBufferDisplayLayer()
    let target: StreamTarget
    /// PS 主机（PC 串流时为 nil）
    private var host: RegisteredHost? { if case .playStation(let h) = target { return h } else { return nil } }
    /// PC 串流是否在进行（moonlight-common-c 没有句柄，只有全局状态）
    private var pcActive = false
    private(set) var height: Int
    private(set) var fps: Int
    private var reconnectAttempt = 0
    /// 开局阶段（还没出画面）网络类失败的自动重试次数，和安卓 StreamActivity.autoRetries 一致
    private var startRetries = 0
    private var lossWatch = LossWatch()
    private var gamePoll: Task<Void, Never>?
    private var session: OpaquePointer?
    /// V0 隧道：chiaki 连 127.0.0.1，由它经网关转给主机（APTunnel.h）
    private var tunnel: OpaquePointer?
    private var punching = false
    /// 打洞模式的口令：断线后重新打洞要用（第 3 步）
    private var punchToken: String?
    private var repunching = false
    private var lastRepunch = Date.distantPast
    /// 重新打洞时串流被停掉：隧道句柄等重新打洞结束再释放，免得后台线程用到已释放的句柄
    private var tunnelToFree: OpaquePointer?

    /// 每秒检查一次：4 秒没收到网关的任何包（转发线程每 5 秒 PING 一次）→ 换网络 / NAT 过期，
    /// 重新 STUN（同一个 socket）→ MQTT 再交换一次 → 低 TTL。会话号不变，网关跟着新地址走
    private func checkTunnel() {
        guard let tunnel, let token = punchToken, !repunching,
              ap_tunnel_idle_ms(tunnel) > 4000, Date().timeIntervalSince(lastRepunch) > 3 else { return }
        repunching = true
        lastRepunch = Date()
        let handle = UInt(bitPattern: tunnel)
        Task { @MainActor in
            let t0 = Date()
            let stun: (String, Int)? = await Task.detached {
                var ip = [CChar](repeating: 0, count: 64)
                var port: Int32 = 0
                return ap_tunnel_restun(OpaquePointer(bitPattern: handle), &ip, ip.count, &port) ? (String(cString: ip), Int(port)) : nil
            }.value
            var note = "repunch: "
            if let stun {
                do {
                    _ = try await Rendezvous.exchange(token: token, ip: stun.0, port: UInt16(stun.1))
                    let got = await Task.detached { ap_tunnel_repunch(OpaquePointer(bitPattern: handle)) }.value
                    note += "\(got ? "ok" : "no gateway punch") \(stun.0):\(stun.1) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms"
                } catch {
                    note += "mqtt \(error)"
                }
            } else {
                note += "stun failed"
            }
            Log.core.info("\(note, privacy: .public)")
            repunching = false
            if let pending = tunnelToFree {
                tunnelToFree = nil
                ap_tunnel_stop(pending)
            }
        }
    }

    /// STUN（C，阻塞）→ MQTT 交换（异步）→ 低 TTL + HELLO（C，阻塞）；返回隧道句柄和过程记录
    private static func punchTunnel(token: String, console: String) async -> (tunnel: OpaquePointer?, log: String) {
        var steps: [String] = []
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        let opened: (OpaquePointer?, String, Int, String) = await Task.detached {
            var ip = [CChar](repeating: 0, count: 64), err = [CChar](repeating: 0, count: 128)
            var port: Int32 = 0
            let t = ap_tunnel_open(&ip, ip.count, &port, &err, err.count)
            return (t, String(cString: ip), Int(port), String(cString: err))
        }.value
        guard let tunnel = opened.0 else { return (nil, "stun: \(opened.3)") }
        steps.append("stun \(opened.1):\(opened.2) @\(ms())ms")
        let peer: (ip: String, port: UInt16)
        do {
            peer = try await Rendezvous.exchange(token: token, ip: opened.1, port: UInt16(opened.2))
        } catch {
            ap_tunnel_stop(tunnel)
            return (nil, steps.joined(separator: ", ") + ", mqtt: \(error)")
        }
        steps.append("gateway \(peer.ip):\(peer.port) @\(ms())ms")
        let handle = UInt(bitPattern: tunnel)
        let err: String? = await Task.detached {
            var err = [CChar](repeating: 0, count: 128)
            let t = OpaquePointer(bitPattern: handle)
            return ap_tunnel_connect(t, peer.ip, Int32(peer.port), true, token, console, &err, err.count) ? nil : String(cString: err)
        }.value
        if let err {
            ap_tunnel_stop(tunnel)
            return (nil, steps.joined(separator: ", ") + ", connect: \(err)")
        }
        steps.append("session @\(ms())ms")
        return (tunnel, steps.joined(separator: ", "))
    }
    /// chiaki 线程会读；只在会话开始前写入、结束后清空
    nonisolated(unsafe) private var decoder: VideoDecoder?
    nonisolated private let audio = AudioPlayer()
    private let controller = ControllerInput()
    private var statsTimer: Timer?
    private var retainedSelf: Unmanaged<StreamSession>?

    /// 经打洞的隧道串流（人在外面、网关 HTTP 连不上时由首页决定）
    let viaTunnel: Bool

    init(target: StreamTarget, height: Int, fps: Int, viaTunnel: Bool = false) {
        self.viaTunnel = viaTunnel
        self.target = target
        self.height = height
        self.fps = fps
        displayLayer.videoGravity = .resizeAspect
    }

    func start() {
        startBackend()
        if case .ended = phase { return }
        controller.onState = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                let active = Self.isInputActive(state)
                if active != self.inputActive { self.inputActive = active }
                var s = self.mapping.apply(to: state)
                if let session = self.session {
                    ap_session_set_controller(session, &s)
                } else if self.pcActive {
                    PCInput.send(s)
                }
            }
        }
        mapping = MappingStore.shared.resolve(hostID: target.id, titleID: nil)
        if host != nil { startGamePoll() }
        controller.onMenuRequested = { [weak self] in self?.menuOpen = true }
        controller.onRemoteMenu = { [weak self] in
            // 菜单已开时由界面的返回键处理关闭
            if self?.menuOpen == false { self?.menuOpen = true }
        }
        controller.start()
        Platform.keepAwake(true)
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateOverlay() }
        }
    }

    private func startBackend() {
        switch target {
        case .playStation(let host): startChiaki(host)
        case .pc(let pc): startPC(pc)
        }
    }

    /// PC：先经 HTTPS 让电脑启动（或恢复）游戏，再建立 moonlight 会话。moonlight 的连接调用会阻塞，放到后台线程
    private func startPC(_ pc: PCStreamTarget) {
        guard !pcActive else { return }
        switch phase {
        case .reconnecting, .waitingForRelease: break
        default: phase = .connecting
        }
        pcActive = true
        decoder = VideoDecoder(codec: pc.hevc ? .hevc : .h264, renderer: displayLayer.sampleBufferRenderer)
        decoder?.onNeedKeyframe = { ml_stream_request_idr() }
        let retained = Unmanaged.passRetained(self)
        retainedSelf = retained
        let ctx = retained.toOpaque()
        let width = height * 16 / 9, height = height, fps = fps

        Task {
            let riKey = PCCrypto.randomBytes(16)
            let riKeyID = Int32.random(in: 1...Int32.max)
            let client = PCClient(address: pc.host.address, identity: pc.identity, pinnedServerCertDER: pc.host.serverCertDER)
            let launch: PCClient.LaunchResult
            do {
                let info = try await client.serverInfo(https: true)
                // 电脑上已经在跑同一个游戏就恢复，否则新开
                let verb = info.currentGame == pc.app.id ? "resume" : "launch"
                launch = try await client.launch(verb: verb, appID: pc.app.id, width: width, height: height, fps: fps,
                                                 riKey: riKey, riKeyID: riKeyID, hdr: false)
            } catch {
                Log.core.error("pc launch failed: \(String(describing: error), privacy: .public)")
                pcActive = false
                stop(message: String(localized: "电脑没有启动游戏：请确认电脑上的 Sunshine 正在运行，并且已经配对"), isError: true)
                return
            }
            let result: Int32 = await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    var callbacks = MLStreamCallbacks()
                    callbacks.ctx = ctx
                    callbacks.video = { buf, size, _, ctx in
                        guard let buf, let ctx else { return }
                        Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue()
                            .decoder?.decode(UnsafeBufferPointer(start: buf, count: size), framesLost: 0)
                    }
                    callbacks.audio_settings = { channels, rate, ctx in
                        guard let ctx else { return }
                        Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue()
                            .audio.configure(channels: Int(channels), rate: Double(rate))
                    }
                    callbacks.audio_frame = { pcm, frames, ctx in
                        guard let pcm, let ctx else { return }
                        Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue().audio.push(pcm, frames: frames)
                    }
                    callbacks.event = { type, code, extra, low, high, ctx in
                        guard let ctx else { return }
                        let me = Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue()
                        DispatchQueue.main.async { me.handlePCEvent(type: Int(type), code: Int(code), extra: Int(extra), low: low, high: high) }
                    }
                    var config = MLStreamConfig()
                    config.width = Int32(width)
                    config.height = Int32(height)
                    config.fps = Int32(fps)
                    config.bitrate_kbps = Int32(pc.bitrateKbps)
                    config.hevc = pc.hevc
                    config.server_codec_mode_support = Int32(pc.info.codecModeSupport)
                    config.ri_key_id = riKeyID
                    _ = withUnsafeMutableBytes(of: &config.ri_key) { riKey.copyBytes(to: $0) }
                    let status = pc.host.address.withCString { address in
                        pc.info.appVersion.withCString { appVersion in
                            pc.info.gfeVersion.withCString { gfe in
                                (launch.sessionURL ?? "").withCString { url in
                                    config.address = address
                                    config.app_version = appVersion
                                    config.gfe_version = gfe
                                    config.rtsp_session_url = launch.sessionURL == nil ? nil : url
                                    return ml_stream_start(&config, &callbacks)
                                }
                            }
                        }
                    }
                    continuation.resume(returning: status)
                }
            }
            if result != 0, pcActive {
                Log.core.error("pc stream start failed: \(result)")
                pcActive = false
                stop(message: String(localized: "连不上电脑：请确认电脑和本机在同一个网络，防火墙没有拦截 Sunshine"), isError: true)
            }
        }
        Log.core.info("pc session starting host=\(pc.host.address, privacy: .public) app=\(pc.app.title, privacy: .public) \(self.height)p\(self.fps)")
    }

    private func handlePCEvent(type: Int, code: Int, extra: Int, low: UInt16, high: UInt16) {
        switch type {
        case ML_EVENT_CONNECTED:
            phase = .streaming
            reconnectAttempt = 0
        case ML_EVENT_RUMBLE:
            controller.rumble(left: UInt8(low >> 8), right: UInt8(high >> 8))
        case ML_EVENT_POOR_NETWORK:
            show(notice: String(localized: "网络变差，画质可能会自动降低"))
        case ML_EVENT_TERMINATED, ML_EVENT_STAGE_FAILED:
            guard pcActive else { return }
            Log.core.info("pc session ended type=\(type) code=\(code) extra=\(extra)")
            let message = (type == ML_EVENT_TERMINATED && code == 0)
                ? String(localized: "电脑结束了串流")
                : String(localized: "与电脑的连接断开，请重试")
            phase = .ended(message: message, isError: code != 0 || type == ML_EVENT_STAGE_FAILED)
            stop()
        default:
            break
        }
    }

    private func stopBackend(sleepHost: Bool = false) {
        if pcActive {
            pcActive = false
            decoder?.onNeedKeyframe = nil
            ml_stream_stop()   // 等 moonlight 线程结束
            decoder = nil
            audio.stop()
            retainedSelf?.release()
            retainedSelf = nil
        } else {
            stopChiaki(sleepHost: sleepHost)
        }
    }

    /// 只负责 chiaki 会话、解码、音频；手柄和统计在重连时保持不动
    private func startChiaki(_ host: RegisteredHost) {
        guard session == nil else { return }
        switch phase {
        case .reconnecting, .waitingForRelease: break
        default: phase = .connecting
        }
        // 远程直连：经打洞连网关（STUN → MQTT 交换 → 低 TTL → 隧道），chiaki 改连 127.0.0.1
        if viaTunnel || RemoteDirect.forced, tunnel == nil, let gateway = GatewayConfig.saved {
            guard !punching else { return }
            punching = true
            Task { @MainActor in
                let started = Date()
                let result = await Self.punchTunnel(token: gateway.token, console: host.address)
                punching = false
                guard let t = result.tunnel else {
                    Log.core.info("punch failed: \(result.log, privacy: .public)")
                    // 文案按调研第 6.4 节：不提中转，给可操作的办法
                    stop(message: String(localized: "当前网络无法直连家里的主机。可以试试：换一个 WiFi、改用手机流量，或在家里的路由器上打开 IPv6。"),
                         isError: true)
                    return
                }
                Log.core.info("punch ok in \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(result.log, privacy: .public)")
                #if DEBUG
                // 调试：记下最近几次打洞用时，Mac 上用 devicectl 拷出偏好设置读（iPhone 日志拿不到）
                let entry = "\(Date().formatted(date: .omitted, time: .standard)) \(Int(Date().timeIntervalSince(started) * 1000))ms \(result.log)"
                UserDefaults.standard.set(Array(([entry] + (UserDefaults.standard.stringArray(forKey: "DebugPunchLog") ?? [])).prefix(20)),
                                          forKey: "DebugPunchLog")
                #endif
                tunnel = t
                punchToken = gateway.token
                startChiaki(host)
            }
            return
        }
        let hevc = Self.useHEVC(ps5: host.ps5)
        decoder = VideoDecoder(codec: hevc ? .hevc : .h264, renderer: displayLayer.sampleBufferRenderer)

        var config = APSessionConfig()
        config.ps5 = host.ps5
        config.height = Int32(height)
        config.fps = Int32(fps)
        config.h265 = hevc
        _ = withUnsafeMutableBytes(of: &config.regist_key) { host.registKey.prefix(16).copyBytes(to: $0) }
        _ = withUnsafeMutableBytes(of: &config.rp_key) { host.rpKey.prefix(16).copyBytes(to: $0) }
        _ = withUnsafeMutableBytes(of: &config.account_id) { host.accountID.prefix(8).copyBytes(to: $0) }

        var callbacks = APSessionCallbacks()
        callbacks.video = { buf, size, lost, _, ctx in
            guard let buf, let ctx else { return }
            let me = Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue()
            me.decoder?.decode(UnsafeBufferPointer(start: buf, count: size), framesLost: lost)
        }
        callbacks.audio_settings = { channels, rate, ctx in
            guard let ctx else { return }
            Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue()
                .audio.configure(channels: Int(channels), rate: Double(rate))
        }
        callbacks.audio_frame = { pcm, frames, ctx in
            guard let pcm, let ctx else { return }
            Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue().audio.push(pcm, frames: frames)
        }
        callbacks.event = { type, text, isError, left, right, ctx in
            guard let ctx else { return }
            let me = Unmanaged<StreamSession>.fromOpaque(ctx).takeUnretainedValue()
            let message = text.map { String(cString: $0) } ?? ""
            // 只能异步回主线程：主线程停止会话时会等 chiaki 线程结束
            DispatchQueue.main.async { me.handleEvent(type: Int(type), message: message, isError: isError, left: left, right: right) }
        }

        let retained = Unmanaged.passRetained(self)
        retainedSelf = retained
        callbacks.ctx = retained.toOpaque()

        var streamAddress = host.address
        #if DEBUG
        // 调试：-AnyPlayStreamVia 127.0.0.1 让 chiaki 改连本机（V0 隧道测试：Tools/tunnel_client.py 在本机转发到网关）
        if let via = UserDefaults.standard.string(forKey: "AnyPlayStreamVia") { streamAddress = via }
        // 调试：-AnyPlayTunnel YES 经网关隧道串流（V0 第 1 步，App 内 C 转发器）
        if UserDefaults.standard.bool(forKey: "AnyPlayTunnel"), let gateway = GatewayConfig.saved {
            if tunnel == nil {
                var err = [CChar](repeating: 0, count: 128)
                tunnel = ap_tunnel_start(gateway.host, 9311, gateway.token, host.address, &err, err.count)
                Log.core.info("tunnel start \(self.tunnel == nil ? "failed: " + String(cString: err) : "ok", privacy: .public)")
            }
            if tunnel != nil { streamAddress = "127.0.0.1" }
        }
        #endif
        if tunnel != nil { streamAddress = "127.0.0.1" }   // 打洞建好的隧道
        session = streamAddress.withCString { cHost in
            config.host = cHost
            return ap_session_start(&config, &callbacks)
        }
        guard session != nil else {
            retainedSelf?.release()
            retainedSelf = nil
            phase = .ended(message: String(localized: "无法开始串流，请重试"), isError: true)
            return
        }
        let chiaki = session
        decoder?.onNeedKeyframe = { ap_session_request_idr(chiaki) }   // 只在 chiaki 视频线程调用，会话停止前线程已结束
        Log.core.info("session started host=\(host.address, privacy: .public) \(self.height)p\(self.fps)")
    }

    private func stopChiaki(sleepHost: Bool = false) {
        decoder?.onNeedKeyframe = nil   // 异步解码回调可能晚于会话释放
        if let session {
            self.session = nil
            if sleepHost { ap_session_goto_bed(session) }
            ap_session_stop(session)   // 等 chiaki 线程全部结束
        }
        if let tunnel {
            self.tunnel = nil
            if repunching { tunnelToFree = tunnel } else { ap_tunnel_stop(tunnel) }
        }
        decoder = nil
        audio.stop()
        retainedSelf?.release()
        retainedSelf = nil
    }

    /// 结束会话。sleepHost：退出时让主机进入待机（主机设置里可选）
    func stop(message: String = String(localized: "已退出"), isError: Bool = false, sleepHost: Bool = false,
              caller: String = #fileID, line: Int = #line) {
        #if DEBUG
        debugTrace("stream stop from \(caller):\(line) phase=\(phase) message=\(message)")
        #endif
        statsTimer?.invalidate()
        statsTimer = nil
        gamePoll?.cancel()
        gamePoll = nil
        switch phase {
        case .streaming, .reconnecting: Self.lastEnded[target.id] = Date()
        default: break
        }
        controller.stop()
        stopBackend(sleepHost: sleepHost)
        Platform.keepAwake(false)
        if case .ended = phase {} else { phase = .ended(message: message, isError: isError) }
    }

    /// 菜单里换画质：断开后用新参数重新连接
    func restart(height: Int, fps: Int) {
        guard height != self.height || fps != self.fps else { return }
        self.height = height
        self.fps = fps
        menuOpen = false
        stopBackend()
        phase = .connecting
        startBackend()
    }

    /// PS5 支持 HEVC：同码率下画质更好。只有本机有 HEVC 硬件解码时才用（Apple TV 4K、近几年的 iPhone/iPad/Mac 都有）；PS4 只支持 H.264
    /// 免费版不用 HEVC（Pro 功能，release/PRICING.md）
    nonisolated static func useHEVC(ps5: Bool) -> Bool {
        ps5 && ProStore.unlockedSnapshot && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    }

    /// 延迟测试的白块：任意按键按下，或扳机按过一半
    nonisolated static func isInputActive(_ s: APControllerState) -> Bool {
        s.buttons != 0 || s.l2 > 128 || s.r2 > 128
    }

    /// 网络原因的异常断开自动重连；主动退出、主机关机、被占用等不重连
    nonisolated static func shouldReconnect(reason: Int, attempt: Int) -> Bool {
        guard attempt < maxReconnects else { return false }
        return [AP_QUIT_STREAM_LOST, AP_QUIT_CONNECT_FAILED, AP_QUIT_REMOTE_DISCONNECTED].contains(reason)
    }

    private func handleEvent(type: Int, message: String, isError: Bool, left: UInt8, right: UInt8) {
        switch type {
        case AP_EVENT_CONNECTED:
            phase = .streaming
            reconnectAttempt = 0
            startRetries = 0
        case AP_EVENT_RUMBLE:
            controller.rumble(left: left, right: right)
        case AP_EVENT_HAPTICS:
            controller.haptics(left: left, right: right)
        case AP_EVENT_QUIT:
            Log.core.info("session quit: \(message, privacy: .public) error=\(isError) reason=\(left)")
            guard session != nil else { return }   // 已经是我们主动停的
            // 只有已经玩起来之后断开才重连；第一次就连不上直接报原因
            let wasPlaying: Bool = switch phase {
            case .streaming, .reconnecting: true
            default: false
            }
            let waits: Int = if case .waitingForRelease(let n) = phase { n } else { 0 }
            if !wasPlaying, Self.shouldWaitForRelease(reason: Int(left), lastEnded: Self.lastEnded[target.id],
                                                      now: Date(), attempt: waits) {
                stopBackend()
                phase = .waitingForRelease(attempt: waits + 1)
                let attempt = waits + 1
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard case .waitingForRelease(attempt) = phase else { return }
                    startBackend()
                }
                return
            }
            // 开局阶段的网络类失败（11-16 5G 实测：刚退出就重连时主机只回了几十个包、开局没起来）自动再试两次
            if !wasPlaying, Self.shouldReconnect(reason: Int(left), attempt: 0), startRetries < 2 {
                startRetries += 1
                stopBackend()
                phase = .reconnecting(attempt: startRetries)
                let attempt = startRetries
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    guard case .reconnecting(attempt) = phase else { return }
                    startBackend()
                }
                return
            }
            if wasPlaying, Self.shouldReconnect(reason: Int(left), attempt: reconnectAttempt) {
                reconnectAttempt += 1
                stopBackend()
                phase = .reconnecting(attempt: reconnectAttempt)
                let attempt = reconnectAttempt
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard case .reconnecting(attempt) = phase else { return }
                    startBackend()
                }
                return
            }
            phase = .ended(message: Self.quitMessage(Int(left)), isError: isError)
            stop()
        case AP_EVENT_LOGIN_PIN_REQUEST:
            // 主机设置了遥控游玩登录密码，阶段 1 不支持
            phase = .ended(message: String(localized: "主机要求输入登录密码，暂不支持"), isError: true)
            stop()
        default:
            break
        }
    }

    /// 断开原因说人话（说明书 1.5 节）；原始原因只进日志
    nonisolated static func quitMessage(_ reason: Int) -> String {
        switch reason {
        case AP_QUIT_STOPPED: return String(localized: "已退出")
        case AP_QUIT_REQUEST_REJECTED: return String(localized: "主机没有接受连接，可能需要重新配对这台主机")
        case AP_QUIT_REFUSED: return String(localized: "主机拒绝连接：请确认主机设置里已开启遥控游玩")
        case AP_QUIT_IN_USE: return String(localized: "主机正被其他设备遥控游玩，请先断开那台设备")
        case AP_QUIT_RP_CRASH: return String(localized: "主机的遥控游玩出错，请重启主机后再试")
        case AP_QUIT_VERSION_MISMATCH: return String(localized: "主机系统版本与 ACPlay 不兼容，请更新后再试")
        case AP_QUIT_CONNECT_FAILED: return String(localized: "连不上主机：请确认主机已开机，并且和本机连在同一个网络")
        case AP_QUIT_STREAM_LOST: return String(localized: "串流中断：网络不稳定，请重试")
        case AP_QUIT_REMOTE_DISCONNECTED: return String(localized: "主机断开了连接")
        case AP_QUIT_REMOTE_SHUTDOWN: return String(localized: "主机已关机或进入待机")
        default: return String(localized: "连接断开，请重试")
        }
    }

    private func updateOverlay() {
        checkTunnel()
        guard let decoder, session != nil || pcActive else { return }
        let v = decoder.takeStats()
        var net = APSessionStats()
        var total: UInt64 = 0
        overlay.resolution = v.width > 0 ? "\(v.width)×\(v.height)" : "-"
        overlay.fps = v.decodedFrames
        if pcActive {
            // moonlight 不给丢包数，用帧号断档的丢帧比例代替（每秒统计一次）
            var pc = MLStreamStats()
            ml_stream_stats(&pc)
            let frames = UInt64(v.decodedFrames) + UInt64(pc.frames_lost)
            net.packets_lost = UInt64(pc.frames_lost)
            total = frames
            overlay.bitrateMbps = Double(pc.bytes) * 8 / 1_000_000
            overlay.rttMs = Double(pc.rtt_ms)
            overlay.packetLossPercent = frames > 0 ? Double(pc.frames_lost) / Double(frames) * 100 : 0
        } else {
            ap_session_stats(session, true, &net)
            overlay.bitrateMbps = net.measured_bitrate_mbps
            overlay.rttMs = net.rtt_ms
            overlay.packetLossPercent = net.packet_loss * 100
        }
        if lossWatch.update(lossPercent: overlay.packetLossPercent, now: Date()) {
            show(notice: String(localized: "网络变差，画质可能会自动降低"))
        }
        // chiaki 的丢帧数在连续坏帧时会重复计算整段（每次都从最后一个完整帧数起，上游 videoreceiver.c），
        // 网络很差时一秒能报出上千、累计几十万（11-13 iPhone 实测）。每秒最多算一整秒的帧数，数字才可信
        overlay.framesLost += min(v.framesLost, max(fps, 1))
        overlay.decodeMs = v.decodedFrames > 0 ? v.decodeTimeTotal / Double(v.decodedFrames) * 1000 : 0
        overlay.controller = controller.controllerName ?? String(localized: "未连接")
        overlay.rumble = String(localized: "\(controller.rumbleEvents) 次 最大 \(controller.rumbleMax)") + (controller.hapticsAvailable ? "" : String(localized: "（马达不可用）"))
            + (controller.hapticsError.map { " \($0)" } ?? "")
        Log.core.info("stats \(self.overlay.resolution, privacy: .public) fps=\(v.decodedFrames) \(self.overlay.bitrateMbps)Mbps rtt=\(self.overlay.rttMs)ms loss=\(net.packets_lost)/\(total) dec=\(self.overlay.decodeMs)ms errors=\(v.decodeErrors) rumble=\(self.overlay.rumble, privacy: .public)")
    }

    /// 保存映射。forGame：只给当前游戏用（没识别出游戏时存为主机通用）
    func saveMapping(_ new: ButtonMapping, forGame: Bool) {
        let titleID = forGame ? game?.titleID : nil
        MappingStore.shared.set(new, hostID: target.id, titleID: titleID)
        mapping = MappingStore.shared.resolve(hostID: target.id, titleID: game?.titleID)
    }

    /// 当前游戏有没有自己的映射（界面上显示"本游戏专用"）
    var gameHasOwnMapping: Bool {
        guard let id = game?.titleID else { return false }
        return MappingStore.shared.mapping(hostID: target.id, titleID: id) != nil
    }

    private func startGamePoll() {
        gamePoll?.cancel()
        guard let host else { return }
        let address = host.address, ps5 = host.ps5
        gamePoll = Task { [weak self] in
            while !Task.isCancelled {
                let found: CurrentGame?? = await withCheckedContinuation { c in
                    DispatchQueue.global(qos: .utility).async {
                        var r = APDiscoveryResult()
                        guard ap_discover(address, ps5, 1500, &r) else { return c.resume(returning: .none) }
                        let id = Pairing.string(from: r.running_title_id)
                        c.resume(returning: .some(id.isEmpty ? nil : CurrentGame(titleID: id, name: Pairing.string(from: r.running_title_name))))
                    }
                }
                guard let self else { return }
                // 没收到回应时保留上一次的结果
                if case .some(let current) = found, current != self.game {
                    self.game = current
                    self.mapping = MappingStore.shared.resolve(hostID: self.target.id, titleID: current?.titleID)
                    Log.core.info("running game: \(current?.titleID ?? "-", privacy: .public)")
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func show(notice text: String) {
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(5))
            if notice == text { notice = nil }
        }
    }
}

/// 连续几秒丢包偏高时提示一次，之后冷却一段时间不重复提示
struct LossWatch {
    var threshold = 2.0
    var requiredSeconds = 3
    var cooldown: TimeInterval = 30
    private var badSeconds = 0
    private var lastNotice: Date?

    mutating func update(lossPercent: Double, now: Date) -> Bool {
        badSeconds = lossPercent >= threshold ? badSeconds + 1 : 0
        guard badSeconds >= requiredSeconds else { return false }
        if let last = lastNotice, now.timeIntervalSince(last) < cooldown { return false }
        lastNotice = now
        badSeconds = 0
        return true
    }
}

/// 要串流的对象：PlayStation 主机，或一台电脑上的某个游戏
enum StreamTarget {
    case playStation(RegisteredHost)
    case pc(PCStreamTarget)

    /// 设置和按键映射按这个 id 保存
    var id: String {
        switch self {
        case .playStation(let h): return h.id
        case .pc(let p): return "pc-" + p.host.id
        }
    }

    var isPC: Bool {
        if case .pc = self { true } else { false }
    }

    /// 没有手柄也能操作：Mac 用键鼠、iPhone/iPad 用触控板手势（电视上只有手柄）
    var pointerOnly: Bool {
        #if os(tvOS)
        false
        #else
        isPC
        #endif
    }
}

struct PCStreamTarget {
    var host: PCHost
    var app: PCClient.App
    var info: PCClient.ServerInfo
    var identity: PCIdentity
    var hevc: Bool
    var bitrateKbps: Int
}

/// 手柄状态（chiaki 格式）→ moonlight 的按键位和摇杆方向
enum PCInput {
    static func buttons(_ b: UInt32) -> UInt32 {
        let table: [(UInt32, Int32)] = [
            (1 << 0, A_FLAG), (1 << 1, B_FLAG), (1 << 2, X_FLAG), (1 << 3, Y_FLAG),
            (1 << 4, LEFT_FLAG), (1 << 5, RIGHT_FLAG), (1 << 6, UP_FLAG), (1 << 7, DOWN_FLAG),
            (1 << 8, LB_FLAG), (1 << 9, RB_FLAG), (1 << 10, LS_CLK_FLAG), (1 << 11, RS_CLK_FLAG),
            (1 << 12, PLAY_FLAG), (1 << 13, BACK_FLAG), (1 << 14, TOUCHPAD_FLAG), (1 << 15, SPECIAL_FLAG),
        ]
        return table.reduce(0) { b & $1.0 != 0 ? $0 | UInt32($1.1) : $0 }
    }

    /// chiaki 的 Y 轴向下为正，moonlight（XInput）向上为正
    static func send(_ s: APControllerState) {
        ml_stream_controller(buttons(s.buttons), s.l2, s.r2,
                             s.left_x, invert(s.left_y), s.right_x, invert(s.right_y))
    }

    static func invert(_ v: Int16) -> Int16 { v == .min ? .max : -v }
}
