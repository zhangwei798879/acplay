import Foundation
import Security

/// 已配对的主机。注册密钥、rp_key、Account ID 只存本机钥匙串（说明书第 6 节）。
struct RegisteredHost: Codable, Equatable, Identifiable {
    var id: String
    /// 主机 MAC（大写十六进制，和发现回应的 host-id 一致）；IP 变了也能认出同一台主机
    var hostID: String?
    var address: String
    var name: String
    var ps5: Bool
    var target: Int32
    var registKey: Data      // 16 字节
    var rpKey: Data          // 16 字节
    var accountID: Data      // 8 字节
    /// 用户在 App 里起的名字（长按卡片 → 重命名）；空 = 跟主机上设置的名字
    var alias: String?

    init(id: String = UUID().uuidString, hostID: String? = nil, address: String, name: String, ps5: Bool, target: Int32,
         registKey: Data, rpKey: Data, accountID: Data) {
        self.id = id
        self.hostID = hostID
        self.address = address
        self.name = name
        self.ps5 = ps5
        self.target = target
        self.registKey = registKey
        self.rpKey = rpKey
        self.accountID = accountID
    }

    /// 阶段 1 存的记录没有 id，读出时补一个
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        hostID = try c.decodeIfPresent(String.self, forKey: .hostID)
        address = try c.decode(String.self, forKey: .address)
        name = try c.decode(String.self, forKey: .name)
        ps5 = try c.decode(Bool.self, forKey: .ps5)
        target = try c.decode(Int32.self, forKey: .target)
        registKey = try c.decode(Data.self, forKey: .registKey)
        rpKey = try c.decode(Data.self, forKey: .rpKey)
        accountID = try c.decode(Data.self, forKey: .accountID)
        alias = try c.decodeIfPresent(String.self, forKey: .alias)
    }
}

/// 敏感数据的存放处；正式用钥匙串，测试用内存
protocol SecretStore {
    func read(_ key: String) -> Data?
    @discardableResult func write(_ data: Data, for key: String) -> Bool
    func remove(_ key: String)
}

struct KeychainStore: SecretStore {
    var service = "anyplay.registered-host"

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    #if os(macOS) && DEBUG
    // Mac 开发版是临时签名，每次重新编译签名都变，读旧钥匙串项会对每一项弹授权框（实测）。
    // 开发版改存到本机用户目录下的文件里；正式签名的版本仍用钥匙串。
    private func file(_ key: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnyPlay-dev-secrets", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("\(service).\(key)")
    }

    func read(_ key: String) -> Data? { try? Data(contentsOf: file(key)) }

    @discardableResult
    func write(_ data: Data, for key: String) -> Bool {
        let url = file(key)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    func remove(_ key: String) { try? FileManager.default.removeItem(at: file(key)) }
    #else
    func read(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    func write(_ data: Data, for key: String) -> Bool {
        remove(key)
        var attrs = query(key)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attrs[kSecValueData as String] = data
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status != errSecSuccess { Log.core.error("keychain save failed: \(status)") }
        return status == errSecSuccess
    }

    func remove(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
    #endif
}

/// 测试用：内存里的存放处（DEBUG 启动参数 -AnyPlayTestHost 用它，不碰钥匙串）
final class MemorySecretStore: SecretStore {
    private var items: [String: Data] = [:]
    func read(_ key: String) -> Data? { items[key] }
    func write(_ data: Data, for key: String) -> Bool { items[key] = data; return true }
    func remove(_ key: String) { items[key] = nil }
}

/// 多台主机的配对记录，整体作为一条 JSON 存进钥匙串
final class HostStore {
    static var shared = HostStore(secrets: KeychainStore())

    private static let listKey = "hosts"
    private static let legacyKey = "primary"   // 阶段 1 只存一台
    private let secrets: SecretStore

    init(secrets: SecretStore) {
        self.secrets = secrets
        migrateLegacy()
    }

    func all() -> [RegisteredHost] {
        guard let data = secrets.read(Self.listKey) else { return [] }
        return (try? JSONDecoder().decode([RegisteredHost].self, from: data)) ?? []
    }

    func host(id: String) -> RegisteredHost? {
        all().first { $0.id == id }
    }

    /// 同 id 覆盖，否则追加
    @discardableResult
    func save(_ host: RegisteredHost) -> Bool {
        var hosts = all()
        if let i = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[i] = host
        } else {
            hosts.append(host)
        }
        return write(hosts)
    }

    /// 最近一次 PSN 登录得到的 Account ID（不是密码；存下来避免反复登录触发 Sony 的安全验证）
    var psnAccountID: Data? {
        get { secrets.read(Self.psnKey).flatMap { $0.count == 8 ? $0 : nil } }
        set {
            if let newValue { secrets.write(newValue, for: Self.psnKey) } else { secrets.remove(Self.psnKey) }
        }
    }
    private static let psnKey = "psn-account"

    /// 配对和发送时可选的已知账号：最近登录的 PSN 账号 + 各台主机用过的账号（去重）
    func knownAccounts() -> [(id: Data, label: String)] {
        var seen = Set<Data>()
        var result: [(Data, String)] = []
        if let psn = psnAccountID, seen.insert(psn).inserted {
            result.append((psn, String(localized: "PlayStation 账号")))
        }
        for host in all() where seen.insert(host.accountID).inserted {
            result.append((host.accountID, String(localized: "\(host.name) 的账号")))
        }
        return result
    }

    func delete(id: String) {
        _ = write(all().filter { $0.id != id })
    }

    private func write(_ hosts: [RegisteredHost]) -> Bool {
        guard let data = try? JSONEncoder().encode(hosts) else { return false }
        return secrets.write(data, for: Self.listKey)
    }

    private func migrateLegacy() {
        guard let data = secrets.read(Self.legacyKey),
              let host = try? JSONDecoder().decode(RegisteredHost.self, from: data) else { return }
        if save(host) { secrets.remove(Self.legacyKey) }
        Log.core.info("migrated legacy host record")
    }
}
