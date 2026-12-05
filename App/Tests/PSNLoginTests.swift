import XCTest
@testable import AnyPlay

final class PSNLoginTests: XCTestCase {
    func testAuthorizationCodeOnlyFromRedirect() {
        XCTAssertEqual(PSNLogin.authorizationCode(from: URL(string: "https://remoteplay.dl.playstation.net/remoteplay/redirect?code=AbC123&cid=x")!), "AbC123")
        XCTAssertNil(PSNLogin.authorizationCode(from: URL(string: "https://my.account.sony.com/signin?code=AbC123")!))
        XCTAssertNil(PSNLogin.authorizationCode(from: URL(string: "https://remoteplay.dl.playstation.net/remoteplay/redirect?error=denied")!))
    }

    /// 与 chiaki-ng 一致：user_id 转 8 字节小端，再 base64
    func testAccountIDIsLittleEndianUserID() {
        let id = PSNLogin.accountID(fromUserID: "1234567890123456789")
        XCTAssertEqual(id?.count, 8)
        XCTAssertEqual(id, withUnsafeBytes(of: UInt64(1234567890123456789).littleEndian) { Data($0) })
        XCTAssertNil(PSNLogin.accountID(fromUserID: "abc"))
    }

    func testLoginURLHasClientAndRedirect() {
        let url = PSNLogin.loginURL(locale: Locale(identifier: "fr_CA")).absoluteString
        XCTAssertTrue(url.contains("client_id=\(PSNLogin.clientID)"))
        XCTAssertTrue(url.contains("request_locale=fr_CA"))
        XCTAssertTrue(url.contains("redirect_uri=https://remoteplay.dl.playstation.net/remoteplay/redirect"))
    }
}
