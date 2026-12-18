import GameController
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

/// 首页：一排主机卡片，按 ✕ 开玩（说明书第 5、7 节）。
/// 已配对主机在前，局域网里发现但未配对的在后；手动添加放在"更多"里。
struct HomeView: View {
    @StateObject private var discovery = DiscoveryService()
    @StateObject private var pcDiscovery = PCDiscovery()
    @State private var pcStreaming: PCStreamTarget?
    @State private var addingPC = false
    @State private var registered: [RegisteredHost] = HostStore.shared.all()
    @State private var streaming: StreamLaunch?
    @State private var wakingID: String?
    /// 配了网关时，本地发现不到的已配对主机由网关查到的状态（键：RegisteredHost.id），每 10 秒刷新
    @State private var remote: [String: DiscoveredHost] = [:]
    @State private var checkingID: String?
    @State private var reports: [String: NetworkReport] = [:]
    @State private var warning: StreamLaunch?
    @State private var showFeedback = false
    @State private var showAbout = false
    @State private var showBackground = false
    @State private var showPro = false
    @ObservedObject private var pro = ProStore.shared
    #if !os(tvOS)
    @Environment(\.requestReview) private var requestReview
    #endif
    @State private var showControllerTest = false
    @State private var showSendAccount = false
    @FocusState private var focusedCard: String?
    /// 首页出现时主机多半还在"查找中"，默认焦点只能落在第一台已配对的；第一次发现已开机的已配对主机时把焦点挪过去一次
    @State private var movedFocusToOnline = false
    @State private var message = ""
    @State private var pairing: PairingRequest?
    @State private var settingsHost: RegisteredHost?
    @State private var renaming: RegisteredHost?
    @State private var showGateway = false
    /// 相机扫到的 acplay://gateway 链接
    @State private var incomingGateway: GatewayConfig?
    @State private var renameText = ""
    #if DEBUG && !os(tvOS)
    /// 调试：-AnyPlayOpenSheet psn 直接打开 PSN 登录页（查扫码登录用）
    @State private var debugPSN = false
    #endif

    /// 唤醒后等主机回发现包的最长时间
    private static let wakeTimeout: Duration = .seconds(45)

    #if os(tvOS)
    private static let logoSize: CGFloat = 56
    // 首页要一屏放下主机 + 电脑两排，不用往下滚（用户要求）：标题比之前小一号
    private static let greetingSize: CGFloat = 52
    #else
    private static let logoSize: CGFloat = 36
    private static let greetingSize: CGFloat = 40
    #endif

    /// 大标题：按时段问候
    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<11: return String(localized: "早上好，开一局？")
        case 11..<18: return String(localized: "下午好，开一局？")
        default: return String(localized: "晚上好，开一局？")
        }
    }

    /// 标题下一行：几台在线
    private var onlineSummary: String {
        let online = cards.filter { $0.status == .online }.count + pcDiscovery.found.count
        if online > 0 { return String(localized: "\(online) 台主机在线") }
        return discovery.firstScanDone ? String(localized: "暂时没有在线的主机") : String(localized: "正在查找主机…")
    }

    private var cards: [HostCard] {
        HostCards.build(registered: registered, discovered: Array(discovery.hosts.values),
                        firstScanDone: discovery.firstScanDone, remote: remote)
    }

    var body: some View {
        page
            // 串流、手柄测试盖住首页时把背景动效撤掉，不在画面下面空转
            .background { if streaming == nil && pcStreaming == nil && !showControllerTest { HomeBackground() } }
            // 全屏层挂在滚动区外面：挂在 content 上时 tvOS 滚动区会把它裁成整页高度（Apple TV 实测串流画面不完整）
            .streamCover(isPresented: Binding(get: { streaming != nil }, set: { if !$0 { streaming = nil } })) {
                if let launch = streaming {
                    StreamView(target: .playStation(launch.host), height: launch.height, fps: launch.fps, viaTunnel: launch.viaTunnel) { text in
                        #if DEBUG
                        debugTrace("PS stream ended: \(text)")
                        #endif
                        Diagnostics.shared.record(quitMessage: text)
                        streaming = nil
                        message = text
                        discovery.start()
                    }
                }
            }
            .streamCover(isPresented: Binding(get: { pcStreaming != nil }, set: { if !$0 { pcStreaming = nil } })) {
                if let target = pcStreaming {
                    let prefs = PreferencesStore.shared.preferences(for: StreamTarget.pc(target).id)
                    StreamView(target: .pc(target), height: prefs.height, fps: prefs.fps) { text in
                        pcStreaming = nil
                        message = text
                        discovery.start()
                        pcDiscovery.start()
                    }
                }
            }
            .streamCover(isPresented: $showControllerTest) {
                ControllerTestView { showControllerTest = false }
                    .padding(.pagePadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background { AuroraBackground(animated: false) }
            }
            .onAppear {
                discovery.extraAddresses = { HostStore.shared.all().map(\.address) }
                // 远程直连：首页一出现就预连 MQTT，不在家点卡片时省掉 5G 上 2–4 秒的连接（V0 第 3c 步）
                if RemoteDirect.enabled || RemoteDirect.forced, let config = GatewayConfig.saved {
                    Task { await RendezvousPool.shared.prewarm(token: config.token) }
                }
                #if DEBUG
                // 调试：-AnyPlayOpenControllerTest YES 启动后直接打开手柄测试页（截图检查布局用）
                if UserDefaults.standard.bool(forKey: "AnyPlayOpenControllerTest") { showControllerTest = true }
                // 调试：-AnyPlayImportBackground <文件路径> 启动时把这个文件存成自定义背景（测试图片 / GIF / 视频的保存和显示）
                if let path = UserDefaults.standard.string(forKey: "AnyPlayImportBackground") {
                    let url = URL(fileURLWithPath: path)
                    do { try CustomBackground.save(from: url, type: UTType(filenameExtension: url.pathExtension) ?? .data) }
                    catch { debugTrace("import background failed: \(error)") }
                }
                // 调试：-AnyPlayOpenSheet about|feedback|addPC|pair 启动后直接打开对应弹出页（截图检查样式用）
                switch UserDefaults.standard.string(forKey: "AnyPlayOpenSheet") {
                case "about": showAbout = true
                case "background": showBackground = true
                case "pro": showPro = true
                case "hostInfo": settingsHost = registered.first
                case "backgroundUpload": showBackground = true
                case "feedback": showFeedback = true
                case "addPC": addingPC = true
                case "pair": pairing = PairingRequest(discovered: nil)
                case "gateway": showGateway = true
                #if !os(tvOS)
                case "psn": debugPSN = true
                #endif
                default: break
                }
                #if !os(tvOS)
                // 调试：-AnyPlayDebugReviewPrompt YES 启动后在首页触发一次系统评分弹窗（截图验收用）
                if UserDefaults.standard.bool(forKey: "AnyPlayDebugReviewPrompt") {
                    Task {
                        try? await Task.sleep(for: .seconds(1))
                        requestReview()
                    }
                }
                #endif
                // 调试：-AnyPlayGatewayFile <json 文件> 写入网关配置（自动化测试用，口令不出现在命令行）
                if let path = UserDefaults.standard.string(forKey: "AnyPlayGatewayFile"),
                   let data = FileManager.default.contents(atPath: path),
                   let config = try? JSONDecoder().decode(GatewayConfig.self, from: data) {
                    GatewayConfig.saved = config
                }
                #endif
                discovery.start()
                pcDiscovery.start()
            }
    }

    /// 高度不够时整页上下滚动：手机横屏；电视上主机 + 电脑两排超过一屏（Apple TV 实测顶部被顶出屏幕），焦点下移会自动滚
    @ViewBuilder
    private var page: some View {
        #if os(iOS) || os(tvOS)
        ScrollView(.vertical) { content }
        #else
        content
        #endif
    }

    /// 各区块间距：电视上收紧，一屏放下两排卡片
    private static var sectionSpacing: CGFloat {
        #if os(tvOS)
        28
        #else
        40
        #endif
    }

    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var compact: Bool { verticalSizeClass == .compact }
    #else
    private let compact = false
    #endif

    private var content: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : Self.sectionSpacing) {
            HStack(spacing: 16) {
                LogoMark(size: Self.logoSize)
                Text("ACPlay").font(.title2).bold()
                Spacer()
                ControllerChip { showControllerTest = true }
                Menu {
                    Button(pro.isPro ? LocalizedStringKey("ACPlay Pro（已解锁）") : LocalizedStringKey("ACPlay Pro")) { showPro = true }
                    Button("手动添加主机") { pairing = PairingRequest(discovered: nil) }
                    // 电脑串流是 Pro 功能：免费用户点了先看 Pro 介绍（入口不隐藏，release/PRICING.md）
                    Button("添加电脑") { if pro.isPro { addingPC = true } else { showPro = true } }
                    Button("远程连接") { showGateway = true }
                    #if !os(tvOS)
                    Button("发送账号到 Apple TV") { showSendAccount = true }
                    #endif
                    Button("背景") { showBackground = true }
                    Button("反馈") { showFeedback = true }
                    Button("关于") { showAbout = true }
                    Button("手柄测试") { showControllerTest = true }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .chipStyle()
            }
            .focusGroup()

            if compact {
                // iPhone 横屏：省掉大标题，只留一行在线数量
                Text(onlineSummary).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(greeting).font(.system(size: Self.greetingSize, weight: .bold))
                    Text(onlineSummary).foregroundStyle(.secondary)
                }
            }

            #if DEBUG
            if let probe = UserDefaults.standard.string(forKey: "AnyPlayNWProbe") {
                Text(discovery.lastScanInfo + "\n" + discovery.nwProbeResult).font(.footnote).foregroundStyle(.secondary)
                    .onAppear { discovery.nwProbe(probe) }
            }
            #endif
            if discovery.localNetworkBlocked {
                Text("ACPlay 没有\u{201C}本地网络\u{201D}权限，找不到主机。请打开 设置 → 隐私与安全性 → 本地网络，把 ACPlay 随玩 打开。")
                    .foregroundStyle(.orange)
            } else if cards.isEmpty && discovery.firstScanDone {
                // "正在查找主机…"已经显示在大标题下面，这里只在找完还没有时给说明
                Text("没有找到主机。请确认主机已开机或处于待机，并且和本机连在同一个网络。")
                    .foregroundStyle(.secondary)

            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 48) {
                    ForEach(cards) { card in
                        Button { open(card) } label: {
                            HostCardView(card: card, waking: wakingID == card.id, checking: checkingID == card.id,
                                         report: reports[card.id])
                        }
                        .hostCardButtonStyle()
                        .focused($focusedCard, equals: card.id)
                        .contextMenu {
                            if let host = card.registered {
                                Button("重命名") { renameText = host.alias ?? card.name; renaming = host }
                                Button("主机信息") { settingsHost = host }
                                Button("唤醒主机") { wake(host) }
                            }
                        }
                    }
                }
                .padding(.vertical, compact ? 8 : CGFloat.cardRowPadding)
            }
            .scrollClipDisabled()   // 卡片获得焦点放大时不被裁掉
            .focusGroup()
            .fixedSize(horizontal: false, vertical: true)   // 下方出现提示文字时不压缩卡片
            // 第二次起零步骤：焦点默认在已开机的已配对主机上（没有就第一台已配对的），按 ✕ 就开玩
            .defaultFocus($focusedCard, (cards.first { $0.isPaired && $0.status == .online } ?? cards.first(where: \.isPaired))?.id)

            PCSection(discovery: pcDiscovery, onPlay: { target in
                guard pro.isPro else { showPro = true; return }
                discovery.stop()
                pcDiscovery.stop()
                pcStreaming = target
            }, onMessage: { message = $0 })

            if !message.isEmpty {
                Text(message).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, .pagePadding)
        .padding(.vertical, compact ? 8 : .pageVerticalPadding)
        .environment(\.compactPage, compact)
        .onDisappear {
            discovery.stop()
            pcDiscovery.stop()
        }
        .task {
            // 还没设置远程连接：在家时自动找 NAS 上的网关，找到就直接绑定（顾客不用填地址和口令）
            if GatewayConfig.saved == nil, let found = await GatewayDiscovery.find() {
                GatewayConfig.saved = found
                message = String(localized: "已自动连上家里的 ACPlay 网关，出门在外也能查看和唤醒主机")
            }
            while !Task.isCancelled {
                await refreshRemote()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .onChange(of: discovery.hosts) { _, hosts in
            syncRecords(with: Array(hosts.values))
            continueWakingIfReady()
            focusOnlineHostOnce()
        }
        .pageSheet(isPresented: $addingPC) {
            AddPCView(discovery: pcDiscovery) { addingPC = false }
                .padding(.pagePadding)
                .sheetLayout(minWidth: 560)
        }
        .alert("网络状况不建议串流", isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } }),
               presenting: warning) { launch in
            Button("仍然开玩") { begin(launch) }
            Button("取消", role: .cancel) {}
        } message: { launch in
            Text(([launch.report.summary] + launch.report.advice).joined(separator: "\n"))
        }
        .pageSheet(item: $pairing) { request in
            PairingView(discovered: request.discovered) { host in
                HostStore.shared.save(host)
                registered = HostStore.shared.all()
                pairing = nil
                message = String(localized: "已配对 \(host.name)，按 ✕ 开始游玩")
            }
        }
        .pageSheet(isPresented: $showFeedback) {
            FeedbackView(discovered: Array(discovery.hosts.values)) { showFeedback = false }
                .padding(.pagePadding)
                .sheetLayout(minWidth: 640)
        }
        #if !os(tvOS)
        .pageSheet(isPresented: $showSendAccount) {
            SendAccountView { showSendAccount = false }
                .padding(.pagePadding)
                .sheetLayout(minWidth: 560)
        }
        #endif
        #if DEBUG && !os(tvOS)
        .pageSheet(isPresented: $debugPSN) {
            PSNLoginView { id in
                Log.core.info("psn debug result \(id == nil ? "nil" : "ok", privacy: .public)")
                message = id == nil ? "PSN 登录：取消或失败" : "PSN 登录成功，已取得 Account ID"
                debugPSN = false
            }
        }
        #endif
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名字", text: $renameText)
            Button("保存") {
                if var host = renaming {
                    let text = renameText.trimmingCharacters(in: .whitespaces)
                    host.alias = text.isEmpty ? nil : text
                    HostStore.shared.save(host)
                    registered = HostStore.shared.all()
                }
                renaming = nil
            }
            Button("恢复主机上的名字") {
                if var host = renaming {
                    host.alias = nil
                    HostStore.shared.save(host)
                    registered = HostStore.shared.all()
                }
                renaming = nil
            }
            Button("取消", role: .cancel) { renaming = nil }
        } message: {
            Text("只改这台设备上显示的名字，不影响主机。")
        }
        // 扫码添加网关：系统相机扫到 acplay://gateway?… 打开 App
        .onOpenURL { url in
            guard let config = GatewayConfig(shareURL: url) else { return }
            incomingGateway = config
            showGateway = true
        }
        .pageSheet(isPresented: $showGateway) {
            GatewayView(incoming: incomingGateway) { showGateway = false; incomingGateway = nil }
                .padding(.pagePadding)
                .sheetLayout(minWidth: 720)
        }
        // 第 3 次成功串流结束、回到首页后请求评分（ReviewPrompt）
        .onChange(of: streaming == nil && pcStreaming == nil) { _, idle in
            guard idle, ReviewPrompt.pending else { return }
            ReviewPrompt.pending = false
            #if !os(tvOS)
            Task {
                try? await Task.sleep(for: .seconds(1))
                requestReview()
            }
            #endif
        }
        .pageSheet(isPresented: $showPro) {
            ProView { showPro = false }
                .sheetLayout(minWidth: 680)
        }
        .pageSheet(isPresented: $showBackground) {
            BackgroundPickerView { showBackground = false }
                .sheetLayout(minWidth: 720)
        }
        .pageSheet(isPresented: $showAbout) {
            AboutView { showAbout = false }
                .padding(.pagePadding)
                .sheetLayout(minWidth: 640)
        }
        .pageSheet(item: $settingsHost) { host in
            HostSettingsView(host: host, card: cards.first { $0.registered?.id == host.id }) {
                HostStore.shared.delete(id: host.id)
                PreferencesStore.shared.remove(hostID: host.id)
                MappingStore.shared.removeAll(hostID: host.id)
                registered = HostStore.shared.all()
                settingsHost = nil
            }
        }
    }

    private func open(_ card: HostCard) {
        #if DEBUG
        debugTrace("open card \(card.id) status=\(card.status)")
        #endif
        guard let host = card.registered else {
            pairing = PairingRequest(discovered: card.discovered)
            return
        }
        if card.viaGateway {
            Task { await openRemote(host) }
            return
        }
        switch card.status {
        case .online:
            play(host)
        case .standby:
            wake(host)
        case .offline:
            Task { await openRemote(host) }
        case .searching:
            message = String(localized: "正在查找主机，请稍候")
        }
    }

    /// 本地发现不到（不在家、或 PS4 不回应外网发现）：
    /// 设置了家里的网关 → 问网关状态，待机就请网关唤醒、等开机后进画面；
    /// 没设置 → 按记下的地址试串流端口（注意：PS4 待机时 9295 也能连上，这条只是兜底）
    private func openRemote(_ host: RegisteredHost) async {
        guard let config = GatewayConfig.saved else {
            message = String(localized: "正在按地址连接 \(host.name)…")
            if await NetworkCheck.reachable(address: host.address) {
                play(host)
            } else {
                message = String(localized: "找不到 \(host.name)：请确认主机已开机，并且和本机连在同一个网络（在外面需要先设置远程连接）")
            }
            return
        }
        do {
            message = String(localized: "正在通过家里的网关查看 \(host.name)…")
            // 网关是域名/公网地址时串流也走它（路由器端口转发），否则连主机内网 IP
            var target = host
            target.address = config.streamAddress(for: host.address)
            switch try await Gateway.state(of: host.address, config: config) {
            case .ready:
                play(target, viaTunnel: Gateway.usingTunnel)
            case .notFound:
                message = String(localized: "网关没找到 \(host.name)：请确认主机已开机或待机，并且和网关在同一个网络")
            case .standby:
                wakingID = host.id
                message = String(localized: "正在唤醒 \(host.name)…")
                try await Gateway.wake(host, config: config)
                // PS4 从待机醒来一般 10–25 秒，每 3 秒问一次，最多等 wakeTimeout
                let deadline = Date().addingTimeInterval(45)
                while Date() < deadline {
                    try? await Task.sleep(for: .seconds(3))
                    guard wakingID == host.id else { return }
                    if try await Gateway.state(of: host.address, config: config) == .ready {
                        wakingID = nil
                        StreamSession.markJustWoke(host.id)
                        play(target, viaTunnel: Gateway.usingTunnel)
                        return
                    }
                }
                wakingID = nil
                message = String(localized: "\(host.name) 没有被唤醒：请在主机的省电设置里开启\u{201C}保持连接到互联网\u{201D}和\u{201C}允许通过网络开启\u{201D}")
            }
        } catch Gateway.Failure.unauthorized {
            message = String(localized: "网关口令不对：请在 更多 → 远程连接 里重新填写")
        } catch {
            wakingID = nil
            message = String(localized: "连不上家里的网关：请检查这台设备能不能访问到家里的网络")
        }
    }

    /// 问网关：本地发现不到的已配对主机现在开机还是待机、叫什么。
    /// 核对网关回的主机 ID，DHCP 换了地址时不会把别的主机认成这台
    private func refreshRemote() async {
        guard streaming == nil, let config = GatewayConfig.saved else {
            if GatewayConfig.saved == nil { remote = [:] }
            return
        }
        let local = Set(discovery.hosts.values.map(\.hostID))
        let targets = registered.filter { !local.contains($0.hostID?.uppercased() ?? "") }
            .map { (id: $0.id, address: $0.address, mac: $0.hostID?.uppercased()) }
        var result: [String: DiscoveredHost] = [:]
        await withTaskGroup(of: (String, String?, DiscoveredHost?).self) { group in
            for t in targets {
                group.addTask { (t.id, t.mac, try? await Gateway.host(at: t.address, config: config)) }
            }
            for await (id, mac, found) in group {
                guard let found else { continue }
                if let mac, !found.hostID.isEmpty, mac != found.hostID { continue }
                result[id] = found
            }
        }
        // 按地址没找到的：用主机 ID 在网关的主机列表里找，找到就把记录改成新地址
        let missing = targets.filter { result[$0.id] == nil && $0.mac?.isEmpty == false }
        if !missing.isEmpty, let all = try? await Gateway.hosts(config: config) {
            var moved: [DiscoveredHost] = []
            for t in missing {
                if let found = all.first(where: { $0.hostID == t.mac }) {
                    result[t.id] = found
                    moved.append(found)
                }
            }
            if !moved.isEmpty { syncRecords(with: moved) }
        }
        remote = result
    }

    /// 一键开玩：体检 → 按结果选画质（不超过主机设置里的上限）→ 进画面；"不建议"时先提示
    private func play(_ host: RegisteredHost, viaTunnel: Bool = false) {
        #if DEBUG
        debugTrace("play \(host.name) checking=\(checkingID ?? "-") waking=\(wakingID ?? "-")")
        #endif
        guard checkingID == nil else { return }
        wakingID = nil
        // 经打洞串流：跳过网络体检（体检直接 ping 主机，人在外面 ping 不到）；画质先用 720p60（5G 实测稳定，第 9 节）
        if viaTunnel || RemoteDirect.forced {
            let report = NetworkReport(latencyMs: 0, jitterMs: 0, lossPercent: 0, link: .unknown, grade: .playable,
                                       height: 720, fps: 60, advice: [])
            let prefs = PreferencesStore.shared.preferences(for: host.id)
            begin(StreamLaunch(host: host, height: min(720, prefs.height, pro.maxHeight), fps: min(60, prefs.fps, pro.maxFPS), report: report, viaTunnel: true))
            return
        }
        checkingID = host.id
        message = String(localized: "正在检查网络…")
        Task {
            let report = await NetworkCheck.run(address: host.address, ps5: host.ps5)
            reports[host.id] = report
            Diagnostics.shared.record(report: report, hostID: host.id)
            checkingID = nil
            let prefs = PreferencesStore.shared.preferences(for: host.id)
            // 免费版最高 720p 30 帧（体检选出 1080p60 也不超过，release/PRICING.md）
            let launch = StreamLaunch(host: host, height: min(report.height, prefs.height, pro.maxHeight),
                                      fps: min(report.fps, prefs.fps, pro.maxFPS), report: report)
            if report.grade == .notRecommended {
                message = report.summary
                warning = launch
            } else {
                begin(launch)
            }
        }
    }

    private func begin(_ launch: StreamLaunch) {
        message = ([launch.report.summary] + launch.report.advice).joined(separator: "  ")
        #if DEBUG
        debugTrace("begin stream \(launch.host.name) \(launch.height)p\(launch.fps) replacing=\(streaming != nil)")
        #endif
        discovery.stop()   // 串流时不扫描
        streaming = launch
    }

    private func wake(_ host: RegisteredHost) {
        guard Pairing.wake(host) else {
            message = String(localized: "唤醒失败，请检查网络后重试")
            return
        }
        wakingID = host.id
        message = String(localized: "正在唤醒 \(host.name)…")
        Task {
            try? await Task.sleep(for: Self.wakeTimeout)
            if wakingID == host.id {
                wakingID = nil
                message = String(localized: "\(host.name) 没有被唤醒：请在主机的省电设置里开启\u{201C}保持连接到互联网\u{201D}和\u{201C}允许通过网络开启\u{201D}")
            }
        }
    }

    private func focusOnlineHostOnce() {
        guard !movedFocusToOnline,
              let online = cards.first(where: { $0.isPaired && $0.status == .online }) else { return }
        movedFocusToOnline = true
        // 用户已经自己挪到别的可用卡片上就不动
        if let current = focusedCard, let card = cards.first(where: { $0.id == current }), card.status == .online { return }
        focusedCard = online.id
    }

    /// 正在唤醒的主机一回到"已开机"就直接进入串流
    private func continueWakingIfReady() {
        guard let id = wakingID, let card = cards.first(where: { $0.id == id }),
              card.status == .online, let host = card.registered else { return }
        StreamSession.markJustWoke(host.id)
        play(host)
    }

    /// IP 变了或旧记录缺 MAC 时写回钥匙串
    private func syncRecords(with hosts: [DiscoveredHost]) {
        let updates = HostCards.recordUpdates(registered: registered, discovered: hosts)
        guard !updates.isEmpty else { return }
        updates.forEach { HostStore.shared.save($0) }
        registered = HostStore.shared.all()
    }
}

struct StreamLaunch {
    var host: RegisteredHost
    var height: Int
    var fps: Int
    var report: NetworkReport
    var viaTunnel = false
}

struct PairingRequest: Identifiable {
    let id = UUID()
    var discovered: DiscoveredHost?
}

private struct HostCardView: View {
    let card: HostCard
    let waking: Bool
    let checking: Bool
    let report: NetworkReport?
    @Environment(\.compactPage) private var compact

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : CGFloat.cardSpacing) {
            if !compact {
                Image(systemName: "gamecontroller.fill")
                    .font(.cardIcon)
                    .foregroundStyle(.white.opacity(card.status == .online ? 0.95 : 0.5))
            }
            Text(card.name.isEmpty ? String(localized: "主机") : card.name)
                .font(.title3).bold()
                .lineLimit(1).minimumScaleFactor(0.7)
            if let detail {
                Text(detail).font(.footnote).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 10) {
                StatusDot(color: color, pulsing: card.status == .online && !waking && !checking)
                Text(statusText)
            }
            .foregroundStyle(.secondary)
            if let report, card.status == .online {
                // 网络红绿灯：最近一次体检的结果
                HStack(spacing: 10) {
                    Circle().fill(Self.color(report.grade)).frame(width: 14, height: 14)
                    Text("网络 \(report.summary)")
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            if let hint { Text(hint).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(compact ? 14 : CGFloat.cardPadding)
        // 高度随内容：tvOS 字号大，固定 220 会把最下面一行挤掉（Apple TV 实测）
        .frame(width: compact ? 300 : 380, alignment: .topLeading)
        .frame(minHeight: compact ? 0 : 220, alignment: .topLeading)
        .opacity(card.status == .offline ? 0.6 : 1)
        .contentShape(Rectangle())   // 整张卡片都能点，不只是文字（iPhone 实测点空白处没反应）
    }

    /// 名字下面一行：主机 IP · 固件版本（玩家挑机器时看固件）
    private var detail: String? {
        let address = card.discovered?.address ?? card.registered?.address
        let firmware = card.discovered?.firmwareVersion.map { String(localized: "固件 \($0)") }
        let parts = [address, firmware].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var statusText: String {
        if waking { return String(localized: "正在唤醒…") }
        if checking { return String(localized: "正在检查网络…") }
        switch card.status {
        case .searching: return String(localized: "查找中…")
        case .online: return String(localized: "已开机")
        case .standby: return String(localized: "待机中")
        case .offline: return String(localized: "未找到")
        }
    }

    static func color(_ grade: NetworkReport.Grade) -> Color {
        switch grade {
        case .smooth, .playable: return .green
        case .marginal: return .yellow
        case .notRecommended: return .red
        }
    }

    /// 主机状态灯
    private var color: Color {
        switch card.status {
        case .online: return .green
        case .standby: return .orange
        case .offline, .searching: return .gray
        }
    }

    /// 找不到的已配对主机不再写提示：IP 已经在名字下面那一行
    private var hint: String? {
        guard card.isPaired else { return String(localized: "未配对 · 按下开始配对") }
        switch card.status {
        case .online: return String(localized: "按下开始游玩")
        case .standby: return String(localized: "按下唤醒并开始游玩")
        case .offline, .searching: return nil
        }
    }
}

/// 主机信息（长按卡片 → 主机信息）：认机器、排查问题时要看的信息 + 这台主机的画质设置 + 删除配对。
/// 顾客找客服时最常被问"主机 IP 是多少"，放在这里随手能看到
private struct HostSettingsView: View {
    let host: RegisteredHost
    let card: HostCard?
    var onUnpair: () -> Void

    private var statusText: String {
        switch card?.status {
        case .online: return String(localized: "已开机")
        case .standby: return String(localized: "待机中")
        case .searching: return String(localized: "查找中…")
        default: return String(localized: "未找到")
        }
    }

    private var firmware: String? { card?.discovered?.firmwareVersion }

    @ViewBuilder
    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title).foregroundStyle(.secondary).frame(minWidth: 110, alignment: .leading)
            #if os(tvOS)
            Text(value)
            #else
            Text(value).textSelection(.enabled)   // IP 可以长按复制，发给客服
            #endif
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var prefs = HostPreferences()
    @State private var confirmUnpair = false

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            Text(card?.name ?? host.name).font(.largeTitle).bold()
            VStack(alignment: .leading, spacing: 10) {
                if let alias = host.alias, !alias.isEmpty {
                    row(String(localized: "主机上的名字"), card?.discovered?.name ?? host.name)
                }
                row(String(localized: "型号"), host.ps5 ? "PS5" : "PS4")
                if let firmware { row(String(localized: "系统版本"), firmware) }
                row(String(localized: "IP 地址"), host.address)
                row(String(localized: "状态"), statusText)
                // 配对用的账号只显示末尾几位，够区分不同用户
                row(String(localized: "配对账号"), "…" + host.accountID.base64EncodedString().suffix(6))
            }
            Picker("分辨率", selection: $prefs.height) {
                Text("720p").tag(720)
                Text(ProStore.shared.isPro ? LocalizedStringKey("1080p") : LocalizedStringKey("1080p（Pro）")).tag(1080)
            }
            .labeled("分辨率")
            if !ProStore.shared.isPro {
                Text("免费版串流最高 720p 30 帧，解锁 ACPlay Pro 后可用 1080p、60 帧和 PS5 的 HEVC 高画质。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Picker("帧率", selection: $prefs.fps) {
                Text("30").tag(30)
                Text(ProStore.shared.isPro ? LocalizedStringKey("60") : LocalizedStringKey("60（Pro）")).tag(60)
            }
            .labeled("帧率")
            Toggle("退出串流时让主机休眠", isOn: $prefs.sleepOnExit)
            HStack(spacing: 30) {
                Button("完成") { dismiss() }
                Button("删除这台主机的配对", role: .destructive) { confirmUnpair = true }
            }
        }
        .pickerStyle(.segmented)
        .padding(.pagePadding)
        .sheetLayout(minWidth: 600)
        .onAppear { prefs = PreferencesStore.shared.preferences(for: host.id) }
        .onChange(of: prefs) { _, new in PreferencesStore.shared.set(new, for: host.id) }
        .confirmationDialog("删除配对后需要重新输入 PIN", isPresented: $confirmUnpair) {
            Button("删除", role: .destructive, action: onUnpair)
        }
    }
}

/// 首页右上角的手柄状态：连着哪个手柄、电量，没连就提示；点它打开手柄测试（里面有蓝牙连接说明）。
/// 只占一小块，主机多了也不挤
private struct ControllerChip: View {
    var action: () -> Void
    @StateObject private var status = ControllerStatus()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                StatusDot(color: status.connected ? .green : .gray)
                    .scaleEffect(0.6)
                Label(status.text, systemImage: status.connected ? "gamecontroller.fill" : "gamecontroller")
                    .lineLimit(1)
            }
        }
        .chipStyle()
        .foregroundStyle(status.connected ? .primary : .secondary)
    }
}

@MainActor
private final class ControllerStatus: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var connected = false
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        // 电量变化没有通知，每分钟刷新一次
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        timer?.invalidate()
    }

    private func refresh() {
        guard let controller = GCController.controllers().first(where: { $0.extendedGamepad != nil }) else {
            connected = false
            text = String(localized: "未连接手柄")
            return
        }
        connected = true
        let name = Self.shortName(controller.vendorName)
        if let battery = controller.battery, battery.batteryState != .unknown {
            text = "\(name) \(Int((battery.batteryLevel * 100).rounded()))%"
        } else {
            text = name
        }
    }

    /// "DualSense Wireless Controller" → "DualSense"，名字太长时只留第一个词
    static func shortName(_ vendor: String?) -> String {
        guard let vendor, !vendor.isEmpty else { return String(localized: "手柄") }
        return vendor.replacingOccurrences(of: " Wireless Controller", with: "")
            .replacingOccurrences(of: " Controller", with: "")
    }
}

extension View {
    /// 首页右上角的小按钮（手柄状态、更多）：iPhone/iPad/Mac 上是玻璃胶囊；
    /// tvOS 保留系统按钮样式，焦点放大和高亮由系统负责
    @ViewBuilder
    func chipStyle() -> some View {
        #if os(tvOS)
        self
        #else
        self.buttonStyle(.plain)
            .menuIndicatorHidden()
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassPanel(Capsule())
        #endif
    }

    @ViewBuilder
    fileprivate func menuIndicatorHidden() -> some View {
        #if os(macOS)
        self.menuStyle(.button).menuIndicator(.hidden)
        #else
        self.menuIndicator(.hidden)
        #endif
    }
}
