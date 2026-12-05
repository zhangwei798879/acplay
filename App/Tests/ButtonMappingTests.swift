import XCTest
@testable import AnyPlay

private func state(buttons: [PadButton] = [], lx: Int16 = 0, ly: Int16 = 0, rx: Int16 = 0, ry: Int16 = 0,
                   l2: UInt8 = 0, r2: UInt8 = 0) -> APControllerState {
    var s = APControllerState()
    s.buttons = buttons.reduce(0) { $0 | $1.bit }
    s.left_x = lx; s.left_y = ly; s.right_x = rx; s.right_y = ry
    s.l2 = l2; s.r2 = r2
    return s
}

final class ButtonMappingTests: XCTestCase {
    func testBitsMatchChiaki() {
        XCTAssertEqual(PadButton.l1.bit, 1 << 8)
        XCTAssertEqual(PadButton.touchpad.bit, 1 << 14)
        XCTAssertEqual(PadButton.ps.bit, 1 << 15)
    }

    func testDefaultIsIdentity() {
        let s = state(buttons: [.cross, .l1], lx: 1000, ly: -2000, r2: 200)
        let out = ButtonMapping.default.apply(to: s)
        XCTAssertEqual(out.buttons, s.buttons)
        XCTAssertEqual(out.left_x, 1000)
        XCTAssertEqual(out.r2, 200)
    }

    func testSwapCrossCircle() {
        var m = ButtonMapping()
        m.addSwap(.cross, .circle)
        XCTAssertEqual(m.apply(to: state(buttons: [.cross])).buttons, PadButton.circle.bit)
        XCTAssertEqual(m.apply(to: state(buttons: [.circle, .l1])).buttons, PadButton.cross.bit | PadButton.l1.bit)
        XCTAssertEqual(m.apply(to: state(buttons: [.cross, .circle])).buttons, PadButton.cross.bit | PadButton.circle.bit)
    }

    func testAddSwapKeepsEachButtonOnce() {
        var m = ButtonMapping()
        m.addSwap(.cross, .circle)
        m.addSwap(.circle, .square)
        XCTAssertEqual(m.swaps, [[.circle, .square]])
        m.addSwap(.l1, .l1)
        XCTAssertEqual(m.swaps.count, 1)
    }

    func testSticksSwapAndInvert() {
        let m = ButtonMapping(swapSticks: true, invertRightY: true)
        let out = m.apply(to: state(lx: 100, ly: 200, rx: 300, ry: 400))
        XCTAssertEqual(out.left_x, 300)
        XCTAssertEqual(out.left_y, 400)
        XCTAssertEqual(out.right_x, 100)
        XCTAssertEqual(out.right_y, -200)
        XCTAssertEqual(ButtonMapping(invertLeftY: true).apply(to: state(ly: .min)).left_y, .max)
    }

    func testRadialDeadzoneRescales() {
        XCTAssertTrue(ButtonMapping.deadzone(3000, 0, 0.1) == (0, 0))          // 约 9%，在死区内
        let full = ButtonMapping.deadzone(32767, 0, 0.1)
        XCTAssertEqual(full.0, 32767)                                           // 推满仍是满幅
        let half = ButtonMapping.deadzone(16384, 0, 0.1)
        XCTAssertEqual(Double(half.0) / 32767, (0.5 - 0.1) / 0.9, accuracy: 0.01)
        let diagonal = ButtonMapping.deadzone(10000, 10000, 0.1)
        XCTAssertEqual(diagonal.0, diagonal.1)                                  // 方向不变
    }

    func testTriggerThreshold() {
        let m = ButtonMapping(triggerThreshold: 0.2)
        let out = m.apply(to: state(l2: 40, r2: 52))
        XCTAssertEqual(out.l2, 0)
        XCTAssertEqual(out.r2, 52)
    }
}

final class MappingStoreTests: XCTestCase {
    func testGameOverridesHostDefault() {
        let store = MappingStore(defaults: UserDefaults(suiteName: "anyplay.tests.\(UUID().uuidString)")!)
        XCTAssertEqual(store.resolve(hostID: "h", titleID: "CUSA1"), .default)

        let hostWide = ButtonMapping(invertRightY: true)
        store.set(hostWide, hostID: "h", titleID: nil)
        XCTAssertEqual(store.resolve(hostID: "h", titleID: "CUSA1"), hostWide)

        let game = ButtonMapping(swaps: [[.cross, .circle]])
        store.set(game, hostID: "h", titleID: "CUSA1")
        XCTAssertEqual(store.resolve(hostID: "h", titleID: "CUSA1"), game)
        XCTAssertEqual(store.resolve(hostID: "h", titleID: "CUSA2"), hostWide)
        XCTAssertEqual(store.resolve(hostID: "other", titleID: "CUSA1"), .default)

        store.removeAll(hostID: "h")
        XCTAssertEqual(store.resolve(hostID: "h", titleID: "CUSA1"), .default)
    }
}
