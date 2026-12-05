import XCTest
@testable import AnyPlay

final class ReconnectPolicyTests: XCTestCase {
    func testReconnectsOnlyForNetworkDrops() {
        XCTAssertTrue(StreamSession.shouldReconnect(reason: AP_QUIT_STREAM_LOST, attempt: 0))
        XCTAssertTrue(StreamSession.shouldReconnect(reason: AP_QUIT_CONNECT_FAILED, attempt: 2))
        XCTAssertFalse(StreamSession.shouldReconnect(reason: AP_QUIT_STREAM_LOST, attempt: StreamSession.maxReconnects))
        XCTAssertFalse(StreamSession.shouldReconnect(reason: AP_QUIT_STOPPED, attempt: 0))
        XCTAssertFalse(StreamSession.shouldReconnect(reason: AP_QUIT_REMOTE_SHUTDOWN, attempt: 0))
        XCTAssertFalse(StreamSession.shouldReconnect(reason: AP_QUIT_IN_USE, attempt: 0))
    }
}

final class LossWatchTests: XCTestCase {
    func testNotifiesAfterSustainedLossWithCooldown() {
        var watch = LossWatch()
        let t0 = Date()
        XCTAssertFalse(watch.update(lossPercent: 3, now: t0))
        XCTAssertFalse(watch.update(lossPercent: 3, now: t0 + 1))
        XCTAssertTrue(watch.update(lossPercent: 3, now: t0 + 2))
        // 冷却期内不重复提示
        for i in 3...10 { XCTAssertFalse(watch.update(lossPercent: 5, now: t0 + Double(i))) }
        // 冷却结束时如果还在持续丢包，立刻再提示
        XCTAssertTrue(watch.update(lossPercent: 3, now: t0 + 40))
        // 恢复正常后要重新累计 3 秒
        XCTAssertFalse(watch.update(lossPercent: 0, now: t0 + 80))
        XCTAssertFalse(watch.update(lossPercent: 3, now: t0 + 81))
        XCTAssertFalse(watch.update(lossPercent: 3, now: t0 + 82))
        XCTAssertTrue(watch.update(lossPercent: 3, now: t0 + 83))
    }

    func testShortSpikeIgnored() {
        var watch = LossWatch()
        let t0 = Date()
        XCTAssertFalse(watch.update(lossPercent: 10, now: t0))
        XCTAssertFalse(watch.update(lossPercent: 10, now: t0 + 1))
        XCTAssertFalse(watch.update(lossPercent: 0, now: t0 + 2))
        XCTAssertFalse(watch.update(lossPercent: 10, now: t0 + 3))
    }
}

final class PreferencesMigrationTests: XCTestCase {
    /// M1 存的设置没有 sleepOnExit 字段，要能读出来
    func testDecodesOlderPreferences() throws {
        let old = #"{"height":720,"fps":30,"showOverlay":false}"#
        let prefs = try JSONDecoder().decode(HostPreferences.self, from: Data(old.utf8))
        XCTAssertEqual(prefs.height, 720)
        XCTAssertEqual(prefs.showOverlay, false)
        XCTAssertEqual(prefs.sleepOnExit, false)
    }

    func testFillModeDefaultsAndPersists() {
        let store = PreferencesStore(defaults: UserDefaults(suiteName: "anyplay.tests.\(UUID().uuidString)")!)
        XCTAssertEqual(store.fillMode, .fit)
        store.fillMode = .stretch
        XCTAssertEqual(store.fillMode, .stretch)
    }
}

final class LatencyEchoTests: XCTestCase {
    func testActiveOnButtonOrDeepTrigger() {
        var s = APControllerState()
        XCTAssertFalse(StreamSession.isInputActive(s))
        s.buttons = 1 << 12                       // Options
        XCTAssertTrue(StreamSession.isInputActive(s))
        s.buttons = 0
        s.r2 = 100
        XCTAssertFalse(StreamSession.isInputActive(s))   // 轻碰扳机不算
        s.r2 = 200
        XCTAssertTrue(StreamSession.isInputActive(s))
        s.r2 = 0
        s.left_x = 30000                          // 摇杆不触发白块
        XCTAssertFalse(StreamSession.isInputActive(s))
    }
}

final class HapticsStrengthTests: XCTestCase {
    private func strength(_ samples: [Int16]) -> (UInt8, UInt8) {
        var l: UInt8 = 9, r: UInt8 = 9
        samples.withUnsafeBufferPointer { ap_haptics_strength($0.baseAddress, samples.count / 2, &l, &r) }
        return (l, r)
    }

    func testSilenceIsZero() {
        XCTAssertTrue(strength([Int16](repeating: 0, count: 60)) == (0, 0))
        XCTAssertTrue(strength([Int16](repeating: 50, count: 60)) == (0, 0))   // 平均 100，不超过门限
    }

    func testFullScaleIsMax() {
        let (l, r) = strength([Int16](repeating: Int16.min, count: 60))
        XCTAssertEqual(l, 255); XCTAssertEqual(r, 255)
    }

    func testChannelsAreSeparateAndWeakIsNonZero() {
        // 左声道 ±8000（×2 = 16000 → 62），右声道很弱但过门限（±60 → 120 → 至少 1）
        let pcm = (0..<30).flatMap { i -> [Int16] in [i % 2 == 0 ? 8000 : -8000, i % 2 == 0 ? 60 : -60] }
        let (l, r) = strength(pcm)
        XCTAssertEqual(l, 62); XCTAssertEqual(r, 1)
    }

    func testEmptyInput() {
        var l: UInt8 = 9, r: UInt8 = 9
        ap_haptics_strength(nil, 0, &l, &r)
        XCTAssertTrue((l, r) == (0, 0))
    }
}

final class WaitForReleaseTests: XCTestCase {
    private let now = Date()

    func testWaitsOnlyRightAfterOwnSession() {
        XCTAssertTrue(StreamSession.shouldWaitForRelease(reason: AP_QUIT_IN_USE, lastEnded: now.addingTimeInterval(-3), now: now, attempt: 0))
        // 很久没在这台主机上串流 → 是别的设备在用，直接提示
        XCTAssertFalse(StreamSession.shouldWaitForRelease(reason: AP_QUIT_IN_USE, lastEnded: now.addingTimeInterval(-60), now: now, attempt: 0))
        XCTAssertFalse(StreamSession.shouldWaitForRelease(reason: AP_QUIT_IN_USE, lastEnded: nil, now: now, attempt: 0))
    }

    /// 刚唤醒的主机先回"正被使用"（店里 2 号机实测）：唤醒后进串流时 markJustWoke，二十秒内仍会等
    func testWaitsAfterWake() {
        XCTAssertTrue(StreamSession.shouldWaitForRelease(reason: AP_QUIT_IN_USE, lastEnded: now.addingTimeInterval(-20), now: now, attempt: 6))
    }

    func testOnlyForInUseAndLimited() {
        XCTAssertFalse(StreamSession.shouldWaitForRelease(reason: AP_QUIT_REFUSED, lastEnded: now, now: now, attempt: 0))
        XCTAssertTrue(StreamSession.shouldWaitForRelease(reason: AP_QUIT_IN_USE, lastEnded: now, now: now, attempt: StreamSession.maxReleaseWaits - 1))
        XCTAssertFalse(StreamSession.shouldWaitForRelease(reason: AP_QUIT_IN_USE, lastEnded: now, now: now, attempt: StreamSession.maxReleaseWaits))
    }
}

final class DirectTouchPreferenceTests: XCTestCase {
    func testDefaultsByDevice() {
        let prefs = HostPreferences()
        XCTAssertTrue(prefs.usesDirectTouch(isPad: true))
        XCTAssertFalse(prefs.usesDirectTouch(isPad: false))
    }

    func testUserChoiceWins() {
        var prefs = HostPreferences()
        prefs.directTouch = false
        XCTAssertFalse(prefs.usesDirectTouch(isPad: true))
        prefs.directTouch = true
        XCTAssertTrue(prefs.usesDirectTouch(isPad: false))
    }

    func testOldDataWithoutFieldDecodes() throws {
        let old = #"{"height":720,"fps":30,"showOverlay":false,"sleepOnExit":true}"#.data(using: .utf8)!
        let prefs = try JSONDecoder().decode(HostPreferences.self, from: old)
        XCTAssertNil(prefs.directTouch)
        XCTAssertEqual(prefs.height, 720)
    }
}
