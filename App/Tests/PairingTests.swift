import XCTest
@testable import AnyPlay

final class ConsoleAccountsTests: XCTestCase {
    func testUserDirectoriesFromListing() {
        let listing = """
        drwxrwxrwx 1 root root 512 Jan 1 2020 .
        drwxrwxrwx 1 root root 512 Jan 1 2020 1a2b3c4d
        drwxrwxrwx 1 root root 512 Jan 1 2020 notauser
        drwxrwxrwx 1 root root 512 Jan 1 2020 0F0E0D0C\r
        """
        XCTAssertEqual(ConsoleAccounts.userDirectories(listing: listing), ["1a2b3c4d", "0F0E0D0C"])
    }

    func testAccountIDAtOffset0x100() {
        var config = Data(count: 0x120)
        let id: [UInt8] = [0xAA, 0x43, 0x61, 0x70, 0x6F, 0x6C, 0x6C, 0x6F]
        config.replaceSubrange(0x100..<0x108, with: id)
        XCTAssertEqual(ConsoleAccounts.accountID(config: config), Data(id))
        XCTAssertNil(ConsoleAccounts.accountID(config: Data(count: 0x120)))   // 未激活
        XCTAssertNil(ConsoleAccounts.accountID(config: Data(count: 0x104)))   // 太短
    }

    func testUsername() {
        XCTAssertEqual(ConsoleAccounts.username(Data("User1\0\0\0".utf8)), "User1")
        XCTAssertNil(ConsoleAccounts.username(Data(count: 16)))
    }
}

final class FTPParsingTests: XCTestCase {
    func testPassivePort() {
        XCTAssertEqual(FTPClient.passivePort("227 Entering Passive Mode (192,168,50,221,195,80)."), 195 * 256 + 80)
        XCTAssertNil(FTPClient.passivePort("227 nonsense"))
    }

    func testTakeReplyHandlesMultilineAndPartial() {
        var buffer = Data("220-Welcome\r\n220-GoldHEN\r\n220 ready\r\n331 Pass".utf8)
        XCTAssertEqual(FTPClient.takeReply(from: &buffer)?.code, 220)
        XCTAssertNil(FTPClient.takeReply(from: &buffer))     // 331 还没收完整
        buffer.append(Data(" required\r\n".utf8))
        XCTAssertEqual(FTPClient.takeReply(from: &buffer)?.code, 331)
        XCTAssertTrue(buffer.isEmpty)
    }
}

final class PairingInputTests: XCTestCase {
    func testPIN() {
        XCTAssertEqual(Pairing.parsePIN("1234 5678"), 12345678)
        XCTAssertNil(Pairing.parsePIN("1234567"))
        XCTAssertNil(Pairing.parsePIN("1234-5678x"))
    }

    func testQuitMessagesAreChinese() {
        // 结果随系统语言变化：只检查是翻译表里的文字，而不是 chiaki 的英文原始原因
        XCTAssertEqual(StreamSession.quitMessage(AP_QUIT_IN_USE), String(localized: "主机正被其他设备遥控游玩，请先断开那台设备"))
        XCTAssertFalse(StreamSession.quitMessage(99).contains("Error"))
    }
}
