import Foundation

/// 家里 NAS 上的 ACPlay 网关（Gateway/acplay_gateway.py）。人不在家时替 App 做两件只能在家里局域网做的事：
/// 问主机是开机还是待机、代发唤醒。画面不经过网关。
/// 11-14 实测：PS4 不回应外网的发现和唤醒；待机时 9295 仍能连上 → 只靠 App 自己分不清、叫不醒。
struct GatewayConfig: Codable, Equatable {
    /// 例如 "192.168.1.8:9310"、"nas.example.com:9310"
    var address: String
    var token: String

    var baseURL: URL? {
        let text = address.contains("://") ? address : "http://\(address)"
        return URL(string: text.hasSuffix("/") ? String(text.dropLast()) : text)
    }

    /// 网关地址里的主机名（去掉协议和端口）
    var host: String { baseURL?.host ?? String(address.split(separator: ":").first ?? "") }

    /// 串流连哪里：网关填的是内网/Tailscale 地址 → 直接连主机的内网 IP；
    /// 填的是域名或公网 IP（路由器做了端口转发）→ 串流也连这个域名，由路由器转给主机。
    /// 同一个公网地址后面一组串流端口只能转给一台主机（11-15 店里 shop 域名方案）。
    func streamAddress(for consoleAddress: String) -> String {
        Self.isLAN(host) ? consoleAddress : host
    }

    static func isLAN(_ host: String) -> Bool {
        if !host.contains(".") || host.hasSuffix(".local") || host.hasSuffix(".ts.net") { return true }
        let p = host.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || p[0] == 127 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
            || (p[0] == 100 && (64...127).contains(p[1]))   // Tailscale 地址段
    }

    private static let key = "gateway.config"
    private static let secrets = KeychainStore(service: "anyplay.gateway")

    /// 扫码添加：已连上的设备把地址和口令放进二维码，新设备用相机扫码导入，不用手输二十多位口令（11-16 用户提出）。
    /// 格式 acplay://gateway?address=…&token=…，安卓 GatewayConfig.shareLink 相同
    var shareURL: URL {
        var c = URLComponents()
        c.scheme = "acplay"
        c.host = "gateway"
        c.queryItems = [.init(name: "address", value: address), .init(name: "token", value: token)]
        // URLComponents 不编码 "+"，有的解析器会把它当空格（安卓 Uri.Builder 会编码成 %2B），统一编码掉
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    init(address: String, token: String) {
        self.address = address
        self.token = token
    }

    /// 解析扫到的二维码；不是 ACPlay 网关链接或口令太短（网关要求至少 16 位）返回 nil
    init?(shareURL url: URL) {
        guard url.scheme?.lowercased() == "acplay", url.host?.lowercased() == "gateway",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let address = items.first(where: { $0.name == "address" })?.value?.trimmingCharacters(in: .whitespaces), !address.isEmpty,
              let token = items.first(where: { $0.name == "token" })?.value, token.count >= 16 else { return nil }
        self.init(address: address, token: token)
    }

    /// 地址存 UserDefaults，口令存钥匙串（和主机注册密钥同样处理）
    static var saved: GatewayConfig? {
        get {
            guard let address = UserDefaults.standard.string(forKey: key),
                  let token = secrets.read("token").map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
            return GatewayConfig(address: address, token: token)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.address, forKey: key)
                secrets.write(Data(newValue.token.utf8), for: "token")
            } else {
                UserDefaults.standard.removeObject(forKey: key)
                secrets.remove("token")
            }
        }
    }
}

enum Gateway {
    enum HostState: Equatable {
        case ready, standby, notFound
    }

    enum Failure: Error {
        case notConfigured, unreachable, unauthorized
    }

    static func ping(_ config: GatewayConfig) async throws {
        _ = try await request(config, path: "/api/v1/ping")
    }

    static func state(of address: String, config: GatewayConfig) async throws -> HostState {
        guard let host = try await host(at: address, config: config) else { return .notFound }
        return host.standby ? .standby : .ready
    }

    /// 网关在家里查到的主机，换成和本地发现一样的结构：首页卡片、主机信息远程时用它显示名字和开机/待机
    /// （11-15：之前远程一律显示"未找到"和配对时的旧名字）
    static func host(at address: String, config: GatewayConfig) async throws -> DiscoveredHost? {
        let json = try await request(config, path: "/api/v1/hosts/\(address)")
        guard json["found"] as? Bool == true else { return nil }
        return discovered(json, address: address)
    }

    /// 网关所在局域网里的全部主机。主机换了 IP（搬家、DHCP 重新分配）时按主机 ID 认回来（11-16：iPhone 上 1 号机
    /// 还记着在家时的 192.168.1.221，换到另一个网络成了 192.168.0.221，按旧地址一直"未找到"）
    static func hosts(config: GatewayConfig) async throws -> [DiscoveredHost] {
        let json = try await request(config, path: "/api/v1/hosts")
        return (json["hosts"] as? [[String: Any]] ?? []).compactMap { item in
            guard let address = item["address"] as? String else { return nil }
            return discovered(item, address: address)
        }
    }

    private static func discovered(_ json: [String: Any], address: String) -> DiscoveredHost {
        DiscoveredHost(hostID: (json["host_id"] as? String ?? "").uppercased(), address: address,
                       name: json["name"] as? String ?? "", firmware: json["system_version"] as? String ?? "",
                       ps5: json["type"] as? String == "PS5", standby: json["state"] as? String != "ready",
                       target: 0, lastSeen: Date())
    }

    static func wake(_ host: RegisteredHost, config: GatewayConfig) async throws {
        // 注册密钥本身就是十六进制字符串（截到第一个 0 字节），和本地唤醒 ap_wakeup 同一个凭据
        let credential = String(decoding: host.registKey.prefix { $0 != 0 }, as: UTF8.self)
        let body = try JSONSerialization.data(withJSONObject: ["address": host.address, "credential": credential, "ps5": host.ps5])
        _ = try await request(config, path: "/api/v1/wake", body: body)
    }

    /// HTTP 刚失败过就先不试（避免每次都等超时），直接走打洞隧道
    @MainActor private static var httpDownUntil = Date.distantPast

    /// 现在是不是经打洞隧道连网关（不在家、没开 Tailscale）：串流也要走打洞，并跳过直接 ping 主机的网络体检
    @MainActor static var usingTunnel: Bool { RemoteDirect.forced || (RemoteDirect.enabled && Date() < httpDownUntil) }

    private static func request(_ config: GatewayConfig, path: String, body: Data? = nil) async throws -> [String: Any] {
        // 远程直连（V0）：HTTP 连不上（不在家、没开 Tailscale）就经打洞隧道调同一个接口；关掉开关回到只用 HTTP
        guard RemoteDirect.enabled || RemoteDirect.forced else { return try await http(config, path: path, body: body, timeout: 6) }
        if await MainActor.run(body: { usingTunnel }) {
            return try await RemoteLink.shared.request(token: config.token, path: path, body: body)
        }
        do {
            return try await http(config, path: path, body: body, timeout: 3)
        } catch Failure.unreachable {
            await MainActor.run { httpDownUntil = Date().addingTimeInterval(60) }
            return try await RemoteLink.shared.request(token: config.token, path: path, body: body)
        }
    }

    private static func http(_ config: GatewayConfig, path: String, body: Data?, timeout: TimeInterval) async throws -> [String: Any] {
        guard let base = config.baseURL, let url = URL(string: base.absoluteString + path) else { throw Failure.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw Failure.unreachable
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw Failure.unauthorized }
        guard code == 200 else { throw Failure.unreachable }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

/// 远程直连（不经 Tailscale、不经中转，打洞直达家里网关）的总开关，"远程连接"里可以关
enum RemoteDirect {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "remoteDirect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "remoteDirect") }
    }

    /// 调试：-AnyPlayPunch YES 总是走打洞（在家也走），测试用
    static var forced: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "AnyPlayPunch")
        #else
        false
        #endif
    }
}

// MARK: - 打洞信令（V0 第 2 步）

import CryptoKit
import Network

/// 经 MQTT（TLS）和网关交换公网地址，格式和 Gateway/acplay_rendezvous.py 一致：
/// 版本(1)=1 | 类型(1) 1 OFFER / 2 ANSWER | 随机数(16) | 时间戳秒(4) | 密文地址(6) | 签名(16)。
/// 公共服务器谁都能订阅话题：话题号由口令派生，地址加密，消息带签名（docs/REMOTE_CONNECT_RESEARCH.md 第 12 节）
enum Rendezvous {
    /// 信令服务器，按顺序试：主服务器 3 秒没回应就换下一个（docs/SIGNALING_CHOICE.md）。和网关的
    /// ACPLAY_MQTT_BROKERS 保持一致；换服务商（如 EMQX Serverless）只改这里和网关环境变量
    struct Broker {
        let host: String
        var port: UInt16 = 8883
        var username: String?
        var password: String?
    }

    static let brokers = [Broker(host: "broker.emqx.io"), Broker(host: "broker.hivemq.com")]

    /// 等网关回应的时间：网关在美国 / 欧洲的服务器上，实测往返 0.2–0.7 秒
    static let answerTimeout: TimeInterval = 3

    enum Failure: Error { case connect, timeout, badReply }

    struct Keys {
        let topic: String
        let enc: SymmetricKey
        let mac: SymmetricKey

        init(token: String) {
            let key = SymmetricKey(data: Data(token.utf8))
            func h(_ label: String) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: key)) }
            topic = "acplay/" + h("acplay-topic").prefix(16).map { String(format: "%02x", $0) }.joined()
            enc = SymmetricKey(data: h("acplay-enc"))
            mac = SymmetricKey(data: h("acplay-mac"))
        }

        func seal(type: UInt8, nonce: Data, ip: String, port: UInt16) -> Data? {
            let parts = ip.split(separator: ".").compactMap { UInt8($0) }
            guard parts.count == 4 else { return nil }
            let plain = Data(parts) + Data([UInt8(port >> 8), UInt8(port & 0xff)])
            let stream = Data(HMAC<SHA256>.authenticationCode(for: nonce + Data([type]), using: enc)).prefix(6)
            let cipher = Data(zip(plain, stream).map { $0 ^ $1 })
            let ts = UInt32(Date().timeIntervalSince1970)
            var body = Data([1, type]) + nonce
            body += Data([UInt8(ts >> 24), UInt8((ts >> 16) & 0xff), UInt8((ts >> 8) & 0xff), UInt8(ts & 0xff)])
            body += cipher
            return body + Data(HMAC<SHA256>.authenticationCode(for: body, using: mac)).prefix(16)
        }

        func open(_ data: Data) -> (type: UInt8, nonce: Data, ip: String, port: UInt16)? {
            let d = Data(data)
            guard d.count == 44, d[0] == 1 else { return nil }
            let body = d.prefix(28), sig = d.suffix(16)
            guard Data(HMAC<SHA256>.authenticationCode(for: body, using: mac)).prefix(16) == sig else { return nil }
            let type = d[1], nonce = d.subdata(in: 2..<18)
            let stream = Data(HMAC<SHA256>.authenticationCode(for: nonce + Data([type]), using: enc)).prefix(6)
            let plain = zip(d.subdata(in: 22..<28), stream).map { $0 ^ $1 }
            return (type, nonce, plain[0..<4].map(String.init).joined(separator: "."), UInt16(plain[4]) << 8 | UInt16(plain[5]))
        }
    }

    /// 发 OFFER（自己的公网地址）、等 ANSWER，返回网关的公网地址。依次试各个信令服务器（主服务器常连着，
    /// RendezvousPool）；全都不通时退回上次成功拿到的网关地址：网关做了端口映射（店里、UPnP）时照样连得上
    static func exchange(token: String, ip: String, port: UInt16) async throws -> (ip: String, port: UInt16) {
        let keys = Keys(token: token)
        do {
            let peer = try await RendezvousPool.shared.exchange(token: token, ip: ip, port: port)
            UserDefaults.standard.set("\(peer.ip):\(peer.port)", forKey: cacheKey(keys))
            return peer
        } catch {
            if let cached = UserDefaults.standard.string(forKey: cacheKey(keys)),
               let colon = cached.lastIndex(of: ":"), let cachedPort = UInt16(cached[cached.index(after: colon)...]) {
                Log.core.info("signaling unreachable, trying last gateway address")
                return (String(cached[..<colon]), cachedPort)
            }
            throw error
        }
    }

    /// 按话题号存（话题号由口令派生，不直接存口令）
    private static func cacheKey(_ keys: Keys) -> String { "gatewayPeer." + keys.topic }

    /// 在一条已连好、已订阅的 MQTT 上做一次交换
    static func exchange(on link: MQTTLink, keys: Keys, ip: String, port: UInt16, timeout: TimeInterval) async throws -> (ip: String, port: UInt16) {
        var nonce = Data(count: 16)
        nonce.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard let offer = keys.seal(type: 1, nonce: nonce, ip: ip, port: port) else { throw Failure.badReply }
        try await link.publish(keys.topic + "/srv", offer)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let payload = try await link.nextPublish(until: deadline)
            if let msg = keys.open(payload), msg.type == 2, msg.nonce == nonce { return (msg.ip, msg.port) }
        }
        throw Failure.timeout
    }
}

/// 最小 MQTT 3.1.1 客户端（只用 QoS 0），走 Network.framework 的 TLS
final class MQTTLink: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    private let queue = DispatchQueue(label: "acplay.mqtt")

    init(host: NWEndpoint.Host, port: NWEndpoint.Port) {
        connection = NWConnection(host: host, port: port, using: .tls)
    }

    func close() { connection.cancel() }

    func connect(clientID: String, username: String? = nil, password: String? = nil, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var done = false
            connection.stateUpdateHandler = { state in
                guard !done else { return }
                switch state {
                case .ready: done = true; c.resume()
                case .failed, .cancelled: done = true; c.resume(throwing: Rendezvous.Failure.connect)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if !done { done = true; c.resume(throwing: Rendezvous.Failure.timeout) }
            }
        }
        var flags: UInt8 = 0x02
        var payload = Self.string(clientID)
        if let username {
            flags |= 0x80
            payload += Self.string(username)
            if let password { flags |= 0x40; payload += Self.string(password) }
        }
        var body = Self.string("MQTT") + Data([4, flags, 0, 60]) + payload
        try await send(Self.packet(0x10, body))
        let (type, ack) = try await readPacket(until: Date().addingTimeInterval(timeout))
        guard type == 0x20, ack.count >= 2, ack[ack.startIndex + 1] == 0 else { throw Rendezvous.Failure.connect }
        body = Data()
    }

    func subscribe(_ topic: String) async throws {
        try await send(Self.packet(0x82, Data([0, 1]) + Self.string(topic) + Data([0])))
        _ = try await readPacket(until: Date().addingTimeInterval(8))   // SUBACK
    }

    /// 保活（PINGREQ）。回应 PINGRESP 由下一次读包时跳过
    func ping() async throws {
        try await send(Data([0xc0, 0x00]))
    }

    func publish(_ topic: String, _ payload: Data) async throws {
        try await send(Self.packet(0x30, Self.string(topic) + payload))
    }

    /// 等下一条 PUBLISH，返回内容
    func nextPublish(until deadline: Date) async throws -> Data {
        while true {
            let (type, body) = try await readPacket(until: deadline)
            guard type >> 4 == 3, body.count >= 2 else { continue }
            let b = Data(body)
            let topicLen = Int(b[0]) << 8 | Int(b[1])
            guard b.count >= 2 + topicLen else { continue }
            return b.subdata(in: (2 + topicLen)..<b.count)
        }
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }

    private func receiveMore(until deadline: Date) async throws {
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else { throw Rendezvous.Failure.timeout }
        let data: Data = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            var done = false
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                self.queue.async {
                    guard !done else { return }
                    done = true
                    if let data, !data.isEmpty { c.resume(returning: data) }
                    else { c.resume(throwing: error ?? Rendezvous.Failure.connect) }
                }
            }
            queue.asyncAfter(deadline: .now() + left) {
                if !done { done = true; c.resume(throwing: Rendezvous.Failure.timeout) }
            }
        }
        buffer += data
    }

    private func readPacket(until deadline: Date) async throws -> (UInt8, Data) {
        while true {
            if let (type, body, used) = Self.parse(buffer) {
                buffer.removeFirst(used)
                return (type, body)
            }
            try await receiveMore(until: deadline)
        }
    }

    private static func parse(_ data: Data) -> (UInt8, Data, Int)? {
        let b = Data(data)
        guard b.count >= 2 else { return nil }
        var length = 0, multiplier = 1, i = 1
        while true {
            guard i < b.count else { return nil }
            let byte = Int(b[i])
            length += (byte & 127) * multiplier
            multiplier *= 128
            i += 1
            if byte & 128 == 0 { break }
            if i > 4 { return nil }
        }
        guard b.count >= i + length else { return nil }
        return (b[0], b.subdata(in: i..<(i + length)), i + length)
    }

    private static func string(_ s: String) -> Data {
        let d = Data(s.utf8)
        return Data([UInt8(d.count >> 8), UInt8(d.count & 0xff)]) + d
    }

    private static func packet(_ type: UInt8, _ body: Data) -> Data {
        var out = Data([type])
        var n = body.count
        repeat {
            var byte = UInt8(n % 128)
            n /= 128
            if n > 0 { byte |= 0x80 }
            out.append(byte)
        } while n > 0
        return out + body
    }
}

/// 不在家时经打洞隧道调网关接口（查状态、唤醒）：只查询的隧道会话（主机 IP 0.0.0.0），建一次反复用；
/// 12 秒收不到网关任何包（转发线程每 5 秒 PING）就当断了，下次请求重建（V0 第 3b 步）
@MainActor final class RemoteLink {
    static let shared = RemoteLink()

    /// 调试：记下建链和请求的每一步，Mac 上用 devicectl 拷偏好设置读（DebugLinkLog）
    static func trace(_ text: String) {
        #if DEBUG
        let entry = "\(Date().formatted(date: .omitted, time: .standard)) \(text)"
        UserDefaults.standard.set(Array(([entry] + (UserDefaults.standard.stringArray(forKey: "DebugLinkLog") ?? [])).prefix(40)),
                                  forKey: "DebugLinkLog")
        #endif
        Log.core.info("link: \(text, privacy: .public)")
    }
    private var handle: UInt = 0          // APTunnel*，跨线程传用整数
    private var opening: Task<UInt, Error>?

    func request(token: String, path: String, body: Data?) async throws -> [String: Any] {
        for attempt in 0..<2 {
            let h = try await link(token: token, fresh: attempt > 0)
            let method: Int32 = body == nil ? 0 : 1
            let bodyText = body.map { String(decoding: $0, as: UTF8.self) }
            let (code, text): (Int32, String) = await Task.detached {
                var out = [CChar](repeating: 0, count: 2048)
                let code = ap_tunnel_api(OpaquePointer(bitPattern: h), method, path, bodyText, &out, out.count, 4000)
                return (code, String(cString: out))
            }.value
            RemoteLink.trace("api \(path) -> \(code)")
            if code == 401 { throw Gateway.Failure.unauthorized }
            if code == 200 {
                return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
            }
            if code > 0 { throw Gateway.Failure.unreachable }
        }
        throw Gateway.Failure.unreachable
    }

    private func link(token: String, fresh: Bool) async throws -> UInt {
        if fresh || (handle != 0 && ap_tunnel_idle_ms(OpaquePointer(bitPattern: handle)) > 12000) {
            if handle != 0 { ap_tunnel_stop(OpaquePointer(bitPattern: handle)) }
            handle = 0
        }
        if handle != 0 { return handle }
        if let opening { return try await opening.value }
        let task = Task<UInt, Error> {
            let opened: (UInt, String, Int) = await Task.detached {
                var ip = [CChar](repeating: 0, count: 64), err = [CChar](repeating: 0, count: 128)
                var port: Int32 = 0
                let t = ap_tunnel_open(&ip, ip.count, &port, &err, err.count)
                return (UInt(bitPattern: t), String(cString: ip), Int(port))
            }.value
            guard opened.0 != 0 else { RemoteLink.trace("stun failed"); throw Gateway.Failure.unreachable }
            RemoteLink.trace("stun \(opened.1):\(opened.2)")
            do {
                let peer = try await Rendezvous.exchange(token: token, ip: opened.1, port: UInt16(opened.2))
                RemoteLink.trace("answer \(peer.ip):\(peer.port)")
                let ok = await Task.detached {
                    var err = [CChar](repeating: 0, count: 128)
                    return ap_tunnel_connect(OpaquePointer(bitPattern: opened.0), peer.ip, Int32(peer.port), true, token, "0.0.0.0", &err, err.count)
                }.value
                RemoteLink.trace("connect \(ok ? "ok" : "failed")")
                guard ok else { throw Gateway.Failure.unreachable }
                return opened.0
            } catch {
                RemoteLink.trace("link error \(error)")
                ap_tunnel_stop(OpaquePointer(bitPattern: opened.0))
                throw error
            }
        }
        opening = task
        defer { opening = nil }
        handle = try await task.value
        Log.core.info("remote link ready")
        return handle
    }
}

/// 常连着的 MQTT：首页出现就预先连好主服务器（5G 上现连要 2–4 秒，第 10.1 节），每 30 秒 PINGREQ 保活；
/// 备用服务器只在主服务器不通时现连。一次只做一个交换（多条请求同时来就排队）（V0 第 3c 步）
actor RendezvousPool {
    static let shared = RendezvousPool()
    private var links: [Int: MQTTLink] = [:]
    private var pingers: [Int: Task<Void, Never>] = [:]
    private var token: String?
    private var busy = false

    /// 预连主服务器：首页出现、App 回到前台时调用
    func prewarm(token: String) async {
        _ = try? await ready(0, token: token)
    }

    func drop() {
        for index in Array(links.keys) { drop(index) }
    }

    private func drop(_ index: Int) {
        pingers[index]?.cancel()
        pingers[index] = nil
        links[index]?.close()
        links[index] = nil
    }

    private func ready(_ index: Int, token: String) async throws -> MQTTLink {
        if self.token != token { drop(); self.token = token }
        if let link = links[index] { return link }
        let broker = Rendezvous.brokers[index]
        let keys = Rendezvous.Keys(token: token)
        let fresh = MQTTLink(host: NWEndpoint.Host(broker.host), port: NWEndpoint.Port(rawValue: broker.port) ?? 8883)
        do {
            try await fresh.connect(clientID: "acpapp-" + UUID().uuidString.prefix(12).lowercased(),
                                    username: broker.username, password: broker.password, timeout: 5)
            try await fresh.subscribe(keys.topic + "/cli")
        } catch {
            fresh.close()
            throw error
        }
        links[index] = fresh
        pingers[index] = Task { [weak fresh] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let fresh, !Task.isCancelled else { return }
                if (try? await fresh.ping()) == nil { await self.drop(index); return }
            }
        }
        Log.core.info("mqtt \(broker.host, privacy: .public) ready")
        return fresh
    }

    /// 依次试各个服务器；主服务器的常连接可能已经悄悄断了，先重连一次再换备用
    func exchange(token: String, ip: String, port: UInt16) async throws -> (ip: String, port: UInt16) {
        while busy { try await Task.sleep(for: .milliseconds(50)) }
        busy = true
        defer { busy = false }
        let keys = Rendezvous.Keys(token: token)
        var attempts = Array(Rendezvous.brokers.indices)
        if links[0] != nil { attempts.insert(0, at: 0) }
        #if DEBUG
        // 调试：-AnyPlaySkipBrokers 0 或 0,1 跳过这些服务器（模拟服务器坏了，测主备切换和"上次地址"）
        let skip = Set((UserDefaults.standard.string(forKey: "AnyPlaySkipBrokers") ?? "").split(separator: ",").compactMap { Int($0) })
        attempts.removeAll { skip.contains($0) }
        #endif
        var lastError: Error = Rendezvous.Failure.connect
        for index in attempts {
            do {
                let link = try await ready(index, token: token)
                return try await Rendezvous.exchange(on: link, keys: keys, ip: ip, port: port, timeout: Rendezvous.answerTimeout)
            } catch {
                let host = Rendezvous.brokers[index].host
                Log.core.info("signaling \(host, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                await MainActor.run { RemoteLink.trace("signaling \(host) failed: \(error)") }
                drop(index)
                lastError = error
            }
        }
        throw lastError
    }
}
