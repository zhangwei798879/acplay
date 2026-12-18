import XCTest
@testable import AnyPlay

/// 上架前的两项（11-20，上架对话要求）：评分请求时机、系统语言不支持时回落英文
final class LaunchPolishTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: "ReviewPromptTests-\(UUID().uuidString)")
    }

    func testReviewAskedOnThirdSuccessfulStreamOnly() {
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.2"))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.2"))
        XCTAssertTrue(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.2"), "第 3 次请求")
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.2"), "同一版本只请求一次")
    }

    func testReviewPromptsOncePerVersionAcrossUpdates() {
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.1"))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.1"))
        XCTAssertTrue(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.1"))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.1"))
        // 升级到 1.0.2 后，新版本可再次触发一次，然后同版本不再触发
        XCTAssertTrue(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.2"))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: false, defaults: defaults, version: "1.0.2"))
    }

    func testFailedOrShortStreamsDoNotCount() {
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 300, isError: true, defaults: defaults))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 119, isError: false, defaults: defaults))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: nil, isError: false, defaults: defaults), "没出过画面")
        // 上面 3 次都不算，再成功 2 次仍不该请求
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 120, isError: false, defaults: defaults))
        XCTAssertFalse(ReviewPrompt.recordEnd(streamedFor: 120, isError: false, defaults: defaults))
        XCTAssertTrue(ReviewPrompt.recordEnd(streamedFor: 120, isError: false, defaults: defaults))
    }

    /// 系统语言是德语、日语等 App 没有的语言时，用英文（开发语言 en）；支持的语言照常匹配
    func testUnsupportedSystemLanguageFallsBackToEnglish() throws {
        let available = Bundle.main.localizations
        XCTAssertTrue(available.contains("en"))
        for preferences in [["de-DE"], ["ja-JP"], ["ko-KR", "de-DE"], ["pt-BR"]] {
            XCTAssertEqual(Bundle.preferredLocalizations(from: available, forPreferences: preferences).first, "en",
                           "\(preferences) 应回落英文")
        }
        XCTAssertEqual(Bundle.preferredLocalizations(from: available, forPreferences: ["zh-Hans-CN"]).first, "zh-Hans")
        XCTAssertEqual(Bundle.preferredLocalizations(from: available, forPreferences: ["fr-CA"]).first, "fr")
        // 英文资源里确实有译文（不是回落成中文原文）
        let en = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(en.localizedString(forKey: "关于", value: nil, table: nil), "About")
        XCTAssertEqual(en.localizedString(forKey: "恢复购买", value: nil, table: nil), "Restore Purchases")
    }
}
