import XCTest
@testable import AnyPlay

final class NetworkReportTests: XCTestCase {
    func testSmoothWiredLAN() {
        let r = NetworkReport.evaluate(rtts: Array(repeating: 3.0, count: 15), link: .wired)
        XCTAssertEqual(r.grade, .smooth)
        XCTAssertEqual(r.height, 1080)
        XCTAssertEqual(r.fps, 60)
        XCTAssertEqual(r.lossPercent, 0)
        XCTAssertTrue(r.advice.isEmpty)
    }

    /// 等级取延迟、抖动、丢包中最差的一项；Wi-Fi 且抖动大时建议插网线
    func testJitteryWiFi() {
        let rtts: [Double?] = [5, 25, 5, 25, 5, 25, 5, 25, 5, 25]   // 平均 15ms，抖动 20ms
        let r = NetworkReport.evaluate(rtts: rtts, link: .wifi)
        XCTAssertEqual(r.jitterMs, 20, accuracy: 0.01)
        XCTAssertEqual(r.grade, .marginal)
        XCTAssertEqual(r.height, 720)
        XCTAssertEqual(r.fps, 30)
        XCTAssertTrue(r.advice.contains(String(localized: "本机用的是 Wi-Fi，改插网线可以减少卡顿")))
    }

    func testLossAndHighLatency() {
        var rtts: [Double?] = Array(repeating: 70.0, count: 17)
        rtts += [nil, nil, nil]                                         // 15% 丢包
        let r = NetworkReport.evaluate(rtts: rtts, link: .wired)
        XCTAssertEqual(r.lossPercent, 15, accuracy: 0.01)
        XCTAssertEqual(r.grade, .notRecommended)
        XCTAssertTrue(r.advice.contains(String(localized: "延迟偏高：请确认主机和本机连在同一个路由器下，主机最好也插网线")))
        XCTAssertTrue(r.advice.contains(String(localized: "丢包较多：靠近路由器或改用 5GHz Wi-Fi，关掉同时在下载的设备")))
        XCTAssertFalse(r.advice.contains(String(localized: "本机用的是 Wi-Fi，改插网线可以减少卡顿")))   // 已经是网线
    }

    func testNoReply() {
        let r = NetworkReport.evaluate(rtts: [nil, nil, nil], link: .wired)
        XCTAssertEqual(r.grade, .notRecommended)
        XCTAssertEqual(r.summary, String(localized: "主机没有回应"))
    }

    func testThresholdBoundaries() {
        XCTAssertEqual(NetworkReport.evaluate(rtts: Array(repeating: 29.9, count: 5), link: .wired).grade, .smooth)
        XCTAssertEqual(NetworkReport.evaluate(rtts: Array(repeating: 30, count: 5), link: .wired).grade, .playable)
        XCTAssertEqual(NetworkReport.evaluate(rtts: Array(repeating: 100, count: 5), link: .wired).grade, .notRecommended)
    }
}
