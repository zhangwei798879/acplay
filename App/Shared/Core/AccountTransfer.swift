import Combine
import Foundation
import Network

/// iPhone/iPad/Mac → Apple TV 传送 PSN Account ID（Apple TV 没有网页组件，不能自己登录 PSN）。
/// 电视在配对的"选择账号"这一步用 Bonjour 广播 _anyplay._tcp；手机找到后发一行 JSON。
/// Account ID 不是密码（只能配合主机屏幕上的 PIN 才能配对），所以只在局域网里明文传输。
enum AccountTransfer {
    static let serviceType = "_anyplay._tcp"
    /// 固定端口：有的路由器不在有线和 Wi-Fi 之间转发 Bonjour（10-29 家里实测 iPhone 看不到电视），
    /// 这时手机直接扫本网段的这个端口
    static let fixedPort: UInt16 = 9311

    /// 允许走苹果设备间的点对点 Wi-Fi（AWDL）：路由器把手机和电视隔开时（10-30 家里实测），
    /// 屏幕镜像能找到电视就是靠这条路
    static var parameters: NWParameters {
        let p = NWParameters.tcp
        p.includePeerToPeer = true
        return p
    }

    struct Payload: Codable, Equatable {
        var accountID: String   // base64，8 字节
        var label: String
    }

    static func encode(_ payload: Payload) -> Data {
        (try? JSONEncoder().encode(payload)).map { $0 + Data([0x0A]) } ?? Data()
    }

    static func decode(_ data: Data) -> (id: Data, label: String)? {
        let line = data.split(separator: 0x0A).first.map(Data.init) ?? data
        guard let payload = try? JSONDecoder().decode(Payload.self, from: line),
              let id = Data(base64Encoded: payload.accountID), id.count == 8 else { return nil }
        return (id, payload.label)
    }

    /// 电视端：广播服务，收到一次有效账号就回调
    final class Receiver {
        private var listener: NWListener?
        private let queue = DispatchQueue(label: "anyplay.transfer.receiver")

        func start(name: String, onReceive: @escaping (Data, String) -> Void) {
            guard listener == nil,
                  let listener = (try? NWListener(using: AccountTransfer.parameters, on: NWEndpoint.Port(rawValue: AccountTransfer.fixedPort)!))
                    ?? (try? NWListener(using: AccountTransfer.parameters)) else { return }
            listener.service = NWListener.Service(name: name, type: AccountTransfer.serviceType)
            listener.newConnectionHandler = { [queue] connection in
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    defer { connection.cancel() }
                    guard let data, let result = AccountTransfer.decode(data) else { return }
                    DispatchQueue.main.async { onReceive(result.id, result.label) }
                }
            }
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    Log.core.error("transfer listener failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        }

        func stop() {
            listener?.cancel()
            listener = nil
        }
    }

    /// 手机端：找局域网里正在等待账号的 Apple TV
    @MainActor
    final class Browser: ObservableObject {
        struct Target: Identifiable, Equatable {
            var id: String { name }
            var name: String
            var endpoint: NWEndpoint
        }

        @Published private(set) var targets: [Target] = []
        /// 查找失败的原因（例如 iOS 不允许访问本地网络），界面上显示
        @Published private(set) var problem: String?
        /// 调试用：查找器状态和收到的原始结果数
        @Published private(set) var debugState = ""
        private var browser: NWBrowser?

        func start() {
            restartBrowsing()
            startSweepFallback()
        }

        private func restartBrowsing() {
            guard browser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: AccountTransfer.serviceType, domain: nil), using: AccountTransfer.parameters)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let raw = results.map { "\($0.endpoint)" }.joined(separator: ", ")
                Task { @MainActor in self?.debugState += " 结果\(results.count)[\(raw)]" }
                let targets = results.compactMap { result -> Target? in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    return Target(name: name, endpoint: result.endpoint)
                }
                Task { @MainActor in self?.targets = targets.sorted { $0.name < $1.name } }
            }
            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.debugState += " 状态:\(state)" }
                let text: String?
                switch state {
                case .failed(let error), .waiting(let error): text = "\(error)"
                default: text = nil
                }
                if let text { Log.core.error("transfer browser: \(text, privacy: .public)") }
                Task { @MainActor in
                    self?.problem = text
                    // App 切到后台等情况下系统会让查找失效（-65569 DefunctConnection），过一会儿重新开始
                    if case .failed = state, let self {
                        self.browser?.cancel()
                        self.browser = nil
                        try? await Task.sleep(for: .seconds(1))
                        self.restartBrowsing()
                    }
                }
            }
            browser.start(queue: .main)
            self.browser = browser
        }

        func stop() {
            browser?.cancel()
            browser = nil
            sweep?.cancel()
            sweep = nil
        }

        private var sweep: Task<Void, Never>?

        /// Bonjour 3 秒内没结果时，挨个连本网段地址的固定端口；连得上的就是正在等待的电视
        func startSweepFallback() {
            sweep = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                while !Task.isCancelled {
                    guard let self, self.targets.isEmpty else { return }
                    let addresses = Subnet.localInterfaces().flatMap { Subnet.scanAddresses(ip: $0.ip, mask: $0.mask) }
                    self.debugState += " 扫描\(addresses.count)"
                    let found = await AccountTransfer.probe(addresses)
                    if !found.isEmpty, self.targets.isEmpty {
                        self.targets = found.map { Target(name: "Apple TV (\($0))", endpoint: .hostPort(host: .init($0), port: .init(rawValue: AccountTransfer.fixedPort)!)) }
                        return
                    }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    /// 并发尝试 TCP 连接，1.5 秒内连上的地址返回
    nonisolated static func probe(_ addresses: [String]) async -> [String] {
        await withTaskGroup(of: String?.self) { group in
            for address in addresses {
                group.addTask {
                    let connection = NWConnection(host: .init(address), port: .init(rawValue: fixedPort)!, using: .tcp)
                    defer { connection.cancel() }
                    let ok = (try? await withTimeout(.milliseconds(1500), onTimeout: { connection.cancel() }) {
                        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
                            var resumed = false
                            connection.stateUpdateHandler = { state in
                                guard !resumed else { return }
                                switch state {
                                case .ready: resumed = true; c.resume(returning: true)
                                case .failed, .waiting, .cancelled: resumed = true; c.resume(returning: false)
                                default: break
                                }
                            }
                            connection.start(queue: DispatchQueue(label: "anyplay.transfer.probe"))
                        }
                    }) ?? false
                    return ok ? address : nil
                }
            }
            var found: [String] = []
            for await result in group { if let result { found.append(result) } }
            return found
        }
    }

    static func send(_ payload: Payload, to endpoint: NWEndpoint) async throws {
        let connection = NWConnection(to: endpoint, using: parameters)
        defer { connection.cancel() }
        try await withTimeout(.seconds(8), onTimeout: { connection.cancel() }) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                var resumed = false
                connection.stateUpdateHandler = { state in
                    guard !resumed else { return }
                    switch state {
                    case .ready:
                        resumed = true
                        connection.send(content: encode(payload), completion: .contentProcessed { error in
                            if let error { c.resume(throwing: error) } else { c.resume() }
                        })
                    case .failed(let error), .waiting(let error):
                        resumed = true
                        c.resume(throwing: error)
                    case .cancelled:
                        resumed = true
                        c.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }
                connection.start(queue: DispatchQueue(label: "anyplay.transfer.send"))
            }
        }
    }
}
