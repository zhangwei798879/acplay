import XCTest
@testable import AnyPlay

private final class MemoryStore: SecretStore {
    var items: [String: Data] = [:]
    func read(_ key: String) -> Data? { items[key] }
    func write(_ data: Data, for key: String) -> Bool { items[key] = data; return true }
    func remove(_ key: String) { items[key] = nil }
}

final class PCCryptoTests: XCTestCase {
    func testIdentityIsCreatedOnceAndImportsForTLS() throws {
        let store = MemoryStore()
        let a = try XCTUnwrap(PCIdentity.loadOrCreate(secrets: store))
        XCTAssertTrue(a.certPEM.hasPrefix("-----BEGIN CERTIFICATE-----"))
        XCTAssertEqual(a.uniqueID.count, 16)
        let b = try XCTUnwrap(PCIdentity.loadOrCreate(secrets: store))
        XCTAssertEqual(a.uniqueID, b.uniqueID)          // 第二次读钥匙串，不重新生成
        XCTAssertNotNil(a.secIdentity())                // PKCS#12 能被系统导入
    }

    func testSignVerifyAndCertSignature() throws {
        let id = try XCTUnwrap(PCIdentity.loadOrCreate(secrets: MemoryStore()))
        let data = Data("challenge".utf8)
        let sig = try XCTUnwrap(PCCrypto.sign(data, keyPEM: id.keyPEM))
        XCTAssertEqual(sig.count, 256)
        XCTAssertTrue(PCCrypto.verify(data, signature: sig, certPEM: id.certPEM))
        XCTAssertFalse(PCCrypto.verify(Data("other".utf8), signature: sig, certPEM: id.certPEM))
        XCTAssertEqual(PCCrypto.certSignature(id.certPEM)?.count, 256)
        XCTAssertNotNil(PCCrypto.der(fromPEM: id.certPEM))
    }

    func testAESAndHashes() {
        let key = Data(repeating: 7, count: 16)
        let plain = Data((0..<32).map { UInt8($0) })
        let enc = PCCrypto.aes(true, key: key, plain)
        XCTAssertNotNil(enc)
        XCTAssertNotEqual(enc, plain)
        XCTAssertEqual(PCCrypto.aes(false, key: key, enc!), plain)
        XCTAssertNil(PCCrypto.aes(true, key: key, Data(count: 15)))   // 必须 16 字节对齐
        // 已知值：SHA-256("abc")
        XCTAssertEqual(PCCrypto.sha256(Data("abc".utf8)).hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(PCCrypto.sha1(Data("abc".utf8)).hex, "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(Data(hex: "0aFF")?.hex, "0aff")
        XCTAssertNil(Data(hex: "abc"))
    }
}

final class PCXMLTests: XCTestCase {
    func testServerInfo() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?><root status_code="200"><hostname>GAMING-LAPTOP</hostname>
        <appversion>7.1.431.-1</appversion><GfeVersion>3.23.0.74</GfeVersion><uniqueid>ABC123</uniqueid>
        <HttpsPort>47984</HttpsPort><mac>aa:bb:cc:dd:ee:ff</mac><ServerCodecModeSupport>259</ServerCodecModeSupport>
        <PairStatus>1</PairStatus><currentgame>0</currentgame><state>SUNSHINE_SERVER_FREE</state></root>
        """
        let info = try XCTUnwrap(PCClient.parseServerInfo(xml))
        XCTAssertEqual(info.hostname, "GAMING-LAPTOP")
        XCTAssertEqual(info.majorVersion, 7)
        XCTAssertTrue(info.paired)
        XCTAssertFalse(info.busy)
        XCTAssertEqual(info.codecModeSupport, 259)
        XCTAssertEqual(PCClient.attribute("status_code", in: xml), "200")
    }

    func testAppList() {
        let xml = """
        <root status_code="200"><App><IsHdrSupported>0</IsHdrSupported><AppTitle>Desktop</AppTitle><ID>881448767</ID></App>
        <App><IsHdrSupported>1</IsHdrSupported><AppTitle>Steam Big Picture</AppTitle><ID>1093255277</ID></App></root>
        """
        let apps = PCClient.parseAppList(xml)
        XCTAssertEqual(apps.map(\.title), ["Desktop", "Steam Big Picture"])
        XCTAssertEqual(apps[1].hdrSupported, true)
    }
}
