import AVFoundation
import XCTest
@testable import AnyPlay

final class PCPointerTests: XCTestCase {
    func testKeyMapLettersDigitsAndSpecials() {
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x00), 0x41)   // A
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x06), 0x5A)   // Z
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x1D), 0x30)   // 0
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x19), 0x39)   // 9
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x7A), 0x70)   // F1
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x6F), 0x7B)   // F12
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x24), 0x0D)   // Return
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x35), 0x1B)   // Esc
        XCTAssertEqual(PCKeyMap.windowsKey(macKeyCode: 0x7E), 0x26)   // ↑
        XCTAssertNil(PCKeyMap.windowsKey(macKeyCode: 0x37))           // Command 留给 macOS
        XCTAssertEqual(PCKeyMap.modifierKeys[0x3A]?.vk, 0xA4)         // Option → 左 Alt
    }

    func testKeyMapHasNoDuplicateTargetsForLetters() {
        let letters = (0..<128).compactMap { PCKeyMap.windowsKey(macKeyCode: UInt16($0)) }.filter { (0x41...0x5A).contains($0) }
        XCTAssertEqual(Set(letters).count, 26)
    }

    func testVideoRectLetterboxesWideWindow() {
        let rect = PCVideoRect.content(bounds: CGRect(x: 0, y: 0, width: 2000, height: 900),
                                       video: CGSize(width: 16, height: 9), gravity: .resizeAspect)
        XCTAssertEqual(rect.height, 900, accuracy: 0.01)
        XCTAssertEqual(rect.width, 1600, accuracy: 0.01)
        XCTAssertEqual(rect.minX, 200, accuracy: 0.01)
    }

    func testVideoRectFillCropsAndStretchUsesBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let fill = PCVideoRect.content(bounds: bounds, video: CGSize(width: 16, height: 9), gravity: .resizeAspectFill)
        XCTAssertEqual(fill.height, 1000, accuracy: 0.01)
        XCTAssertGreaterThan(fill.width, 1000)
        XCTAssertEqual(PCVideoRect.content(bounds: bounds, video: CGSize(width: 16, height: 9), gravity: .resize), bounds)
    }

    func testScrollAmount() {
        XCTAssertEqual(PCScroll.amount(delta: 1, precise: false), 120)
        XCTAssertEqual(PCScroll.amount(delta: -2, precise: false), -240)
        XCTAssertEqual(PCScroll.amount(delta: 10, precise: true), 40)
    }
}

final class PCHIDKeyMapTests: XCTestCase {
    func testHIDUsages() {
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x04), 0x41)   // A
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x1D), 0x5A)   // Z
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x1E), 0x31)   // 1
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x27), 0x30)   // 0
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x28), 0x0D)   // Return
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x3A), 0x70)   // F1
        XCTAssertEqual(PCKeyMap.windowsKey(hidUsage: 0x52), 0x26)   // ↑
        XCTAssertNil(PCKeyMap.windowsKey(hidUsage: 0xE0))           // 修饰键走 hidModifiers
        XCTAssertEqual(PCKeyMap.hidModifiers[0xE3]?.vk, 0x5B)       // ⌘ → Win
    }
}
