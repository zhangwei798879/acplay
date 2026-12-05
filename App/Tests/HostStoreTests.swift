import XCTest
@testable import AnyPlay

private final class MemoryStore: SecretStore {
    var items: [String: Data] = [:]
    func read(_ key: String) -> Data? { items[key] }
    func write(_ data: Data, for key: String) -> Bool { items[key] = data; return true }
    func remove(_ key: String) { items[key] = nil }
}

private func makeHost(id: String = UUID().uuidString, name: String = "PS4") -> RegisteredHost {
    RegisteredHost(id: id, address: "192.168.1.221", name: name, ps5: false, target: 1000,
                   registKey: Data(repeating: 1, count: 16), rpKey: Data(repeating: 2, count: 16),
                   accountID: Data(repeating: 3, count: 8))
}

final class HostStoreTests: XCTestCase {
    func testSaveAppendsAndOverwritesByID() {
        let store = HostStore(secrets: MemoryStore())
        let a = makeHost(id: "a"), b = makeHost(id: "b")
        store.save(a)
        store.save(b)
        var a2 = a
        a2.name = "renamed"
        store.save(a2)
        XCTAssertEqual(store.all().map(\.id), ["a", "b"])
        XCTAssertEqual(store.host(id: "a")?.name, "renamed")
    }

    func testDelete() {
        let store = HostStore(secrets: MemoryStore())
        store.save(makeHost(id: "a"))
        store.save(makeHost(id: "b"))
        store.delete(id: "a")
        XCTAssertEqual(store.all().map(\.id), ["b"])
    }

    /// 阶段 1 的单条记录（没有 id 字段）要迁移成列表，旧键删除
    func testMigratesLegacyRecordWithoutID() throws {
        let secrets = MemoryStore()
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(makeHost())) as! [String: Any]
        legacy["id"] = nil
        secrets.items["primary"] = try JSONSerialization.data(withJSONObject: legacy)

        let store = HostStore(secrets: secrets)
        let hosts = store.all()
        XCTAssertEqual(hosts.count, 1)
        XCTAssertFalse(hosts[0].id.isEmpty)
        XCTAssertEqual(hosts[0].registKey, Data(repeating: 1, count: 16))
        XCTAssertNil(secrets.items["primary"])

        // 再次初始化不会重复迁移，id 保持不变
        XCTAssertEqual(HostStore(secrets: secrets).all().map(\.id), hosts.map(\.id))
    }
}

final class PreferencesStoreTests: XCTestCase {
    func testDefaultsAndPerHostPersistence() {
        let defaults = UserDefaults(suiteName: "anyplay.tests.\(UUID().uuidString)")!
        let store = PreferencesStore(defaults: defaults)
        XCTAssertEqual(store.preferences(for: "x"), HostPreferences())

        var p = HostPreferences()
        p.height = 720
        p.fps = 30
        store.set(p, for: "x")
        XCTAssertEqual(store.preferences(for: "x"), p)
        XCTAssertEqual(store.preferences(for: "y"), HostPreferences())

        store.remove(hostID: "x")
        XCTAssertEqual(store.preferences(for: "x"), HostPreferences())
    }
}

final class PairingValidateTests: XCTestCase {
    func testValidInput() throws {
        let r = Pairing.validate(address: "192.168.1.221", accountID: "AQIDBAUGBwg=", pin: "1234 5678")
        let (account, pin) = try r.get()
        XCTAssertEqual(account, Data([1, 2, 3, 4, 5, 6, 7, 8]))
        XCTAssertEqual(pin, 12345678)
    }

    func testRejectsBadFields() {
        func failure(_ r: Result<(Data, UInt32), Pairing.Failure>) -> Pairing.Failure? {
            if case .failure(let f) = r { return f } else { return nil }
        }
        XCTAssertEqual(failure(Pairing.validate(address: "192.168.50", accountID: "AQIDBAUGBwg=", pin: "12345678")), .badAddress)
        XCTAssertEqual(failure(Pairing.validate(address: "192.168.1.1", accountID: "AQID", pin: "12345678")), .badAccountID)
        XCTAssertEqual(failure(Pairing.validate(address: "192.168.1.1", accountID: "AQIDBAUGBwg=", pin: "1234")), .badPIN)
    }
}
