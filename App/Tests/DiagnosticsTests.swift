import XCTest
@testable import AnyPlay

final class DiagnosticsTests: XCTestCase {
    func testRedactsKeyLikeStrings() {
        XCTAssertEqual(Diagnostics.redact("regist key 0123456789abcdef0123 ok"), "regist key [已隐藏] ok")
        XCTAssertEqual(Diagnostics.redact("account qkNhcG9sbG8= used"), "account [已隐藏] used")
        XCTAssertEqual(Diagnostics.redact("1920×1080 60 fps 12.4 Mbps"), "1920×1080 60 fps 12.4 Mbps")
        XCTAssertEqual(Diagnostics.redact("host 192.168.1.221"), "host 192.168.1.221")
    }

    @MainActor
    func testReportNeverContainsSecrets() {
        let saved = HostStore.shared
        defer { HostStore.shared = saved }
        HostStore.shared = HostStore(secrets: MemorySecretStore())
        let account = Data([0xAA, 0x43, 0x61, 0x70, 0x6F, 0x6C, 0x6C, 0x6F])
        let regist = Data("1a2b3c4d".utf8) + Data(count: 8)
        HostStore.shared.save(RegisteredHost(hostID: "AA", address: "192.168.1.221", name: "1号机", ps5: false,
                                             target: 1000, registKey: regist, rpKey: Data(repeating: 7, count: 16),
                                             accountID: account))
        let text = Diagnostics.shared.build(note: "画面花屏", includeDetails: true, discovered: [], context: "串流中 720p60",
                                           logs: ["10:00:00 [core] regist ok key 0123456789abcdef0123"])
        XCTAssertTrue(text.contains("1号机"))
        XCTAssertTrue(text.contains("画面花屏"))
        XCTAssertTrue(text.contains("场景：串流中 720p60"))
        XCTAssertFalse(text.contains(account.base64EncodedString()))
        XCTAssertFalse(text.contains("1a2b3c4d"))
        XCTAssertFalse(text.contains("0123456789abcdef0123"))   // 日志里的密钥样式内容被隐藏

        let minimal = Diagnostics.shared.build(note: "", includeDetails: false, discovered: [])
        XCTAssertFalse(minimal.contains("1号机"))   // 没同意就不带主机和设备信息
        XCTAssertTrue(minimal.contains("（未填写）"))
    }
}
