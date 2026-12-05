import Combine
import Foundation
import Network

/// 已配对的电脑（Sunshine / GeForce Experience）。服务器证书用来固定 HTTPS，和客户端身份一样存钥匙串。
struct PCHost: Codable, Equatable, Identifiable {
    var id: String              // 服务器的 uniqueid
    var name: String
    var address: String
    var serverCertPEM: String
    var mac: String

    var serverCertDER: Data? { PCCrypto.der(fromPEM: serverCertPEM) }
}

/// 已配对电脑的列表。界面直接观察它：保存 / 删除后卡片马上刷新，不靠各页面自己重读
final class PCHostStore: ObservableObject {
    static var shared = PCHostStore(secrets: KeychainStore())
    private static let key = "pc-hosts"
    private let secrets: SecretStore
    @Published private(set) var hosts: [PCHost] = []

    init(secrets: SecretStore) {
        self.secrets = secrets
        hosts = all()
    }

    func all() -> [PCHost] {
        secrets.read(Self.key).flatMap { try? JSONDecoder().decode([PCHost].self, from: $0) } ?? []
    }

    func save(_ host: PCHost) {
        var hosts = all().filter { $0.id != host.id }
        hosts.append(host)
        write(hosts)
    }

    func delete(id: String) {
        write(all().filter { $0.id != id })
    }

    private func write(_ list: [PCHost]) {
        if let data = try? JSONEncoder().encode(list) { secrets.write(data, for: Self.key) }
        hosts = all()
    }
}

/// 局域网里的电脑：Bonjour 找 _nvstream._tcp（Sunshine 默认广播），再用 serverinfo 读名字和状态；
/// 已配对电脑的地址也定时查一次。手动添加的地址同样走 serverinfo。
@MainActor
final class PCDiscovery: ObservableObject {
    struct Found: Equatable, Identifiable {
        var id: String { info.uniqueID }
        var address: String
        var info: PCClient.ServerInfo
    }

    @Published private(set) var found: [String: Found] = [:]   // 按 uniqueid
    private var browser: NWBrowser?
    private var loop: Task<Void, Never>?
    private var bonjourAddresses: Set<String> = []
    private var sweptAddresses: Set<String> = []
    private var lastSweep: Date?
    private var misses: [String: Int] = [:]

    func start() {
        guard loop == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_nvstream._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results { Task { @MainActor in self?.resolve(result.endpoint) } }
        }
        browser.start(queue: .main)
        self.browser = browser
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        loop?.cancel()
        loop = nil
    }

    /// 手动添加：查一次这个地址
    func probe(_ address: String) async -> Found? {
        guard let identity = PCIdentity.loadOrCreate(),
              let info = try? await PCClient(address: address, identity: identity).serverInfo() else { return nil }
        let entry = Found(address: address, info: info)
        found[info.uniqueID] = entry
        return entry
    }

    /// Bonjour 收不到时的后备（实测有的 iPhone 一个 Bonjour 结果都没有）：逐个问一遍本网段的 47989 端口。
    /// 只在还一台电脑都没找到时做，最多每分钟一次
    private func sweepIfNeeded() async {
        guard found.isEmpty, bonjourAddresses.isEmpty, lastSweep.map({ Date().timeIntervalSince($0) > 60 }) ?? true,
              let identity = PCIdentity.loadOrCreate() else { return }
        lastSweep = Date()
        let candidates = Subnet.localInterfaces().flatMap { Subnet.scanAddresses(ip: $0.ip, mask: $0.mask) }
        var hits: [String] = []
        await withTaskGroup(of: String?.self) { group in
            for address in candidates {
                group.addTask {
                    (try? await PCClient(address: address, identity: identity).serverInfo(timeout: 1.5)) != nil ? address : nil
                }
            }
            for await hit in group { if let hit { hits.append(hit) } }
        }
        Log.core.info("pc sweep: \(candidates.count) addresses, found \(hits, privacy: .public)")
        sweptAddresses.formUnion(hits)
    }

    private func refresh() async {
        await sweepIfNeeded()
        var addresses = bonjourAddresses.union(sweptAddresses)
        PCHostStore.shared.all().forEach { addresses.insert($0.address) }
        var next: [String: Found] = [:]
        await withTaskGroup(of: Found?.self) { group in
            for address in addresses {
                group.addTask {
                    guard let identity = PCIdentity.loadOrCreate() else { return nil }
                    do {
                        return Found(address: address, info: try await PCClient(address: address, identity: identity).serverInfo())
                    } catch {
                        Log.core.debug("pc serverinfo \(address, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                        return nil
                    }
                }
            }
            for await entry in group { if let entry { next[entry.info.uniqueID] = entry } }
        }
        // 一次没应答不算离线（无线偶尔丢包），连续 3 次才去掉，免得卡片和弹窗闪没
        for id in next.keys { misses[id] = nil }
        for (id, entry) in found where next[id] == nil {
            misses[id, default: 0] += 1
            if misses[id, default: 0] < 3 { next[id] = entry } else { misses[id] = nil }
        }
        found = next
    }

    /// Bonjour 只给服务名；连一下拿到对端 IP
    private func resolve(_ endpoint: NWEndpoint) {
        // 只要 IPv4：IPv6 链路本地地址带网卡后缀，拼进 URL 后 HTTP 请求会失败
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        connection.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else {
                if case .failed = state { connection.cancel() }
                return
            }
            if case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint {
                var text = "\(host)"
                if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }   // 去掉 IPv6 的网卡后缀
                Task { @MainActor in self?.bonjourAddresses.insert(text) }
            }
            connection.cancel()
        }
        connection.start(queue: .main)
    }
}
