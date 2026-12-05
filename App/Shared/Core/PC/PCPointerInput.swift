import AVFoundation
import CoreGraphics

/// 电脑串流的键鼠输入：Mac 的键盘鼠标、iPhone/iPad 的触控板手势都换算成这里的调用。
/// 只在串流电脑、菜单关着时使用；PlayStation 串流不走这里。
enum PCPointer {
    static func move(dx: CGFloat, dy: CGFloat) {
        ml_stream_mouse_move(clamp(dx), clamp(dy))
    }

    /// point：在视图坐标里（左上为原点）；content：画面在视图里实际占的区域
    static func position(_ point: CGPoint, in content: CGRect) {
        guard content.width > 1, content.height > 1 else { return }
        let x = min(max(point.x - content.minX, 0), content.width - 1)
        let y = min(max(point.y - content.minY, 0), content.height - 1)
        ml_stream_mouse_position(clamp(x), clamp(y), clamp(content.width), clamp(content.height))
    }

    static func button(_ button: Int32, down: Bool) {
        ml_stream_mouse_button(down, button)
    }

    static func click(_ button: Int32) {
        ml_stream_mouse_button(true, button)
        ml_stream_mouse_button(false, button)
    }

    /// 已经换算成滚轮单位（120 = 一格），正数向上 / 向右
    static func scroll(vertical: Int, horizontal: Int) {
        ml_stream_scroll(clamp(CGFloat(vertical)), clamp(CGFloat(horizontal)))
    }

    static func key(_ vk: UInt16, down: Bool, modifiers: UInt8) {
        ml_stream_key(vk, down, modifiers)
    }

    static func tap(_ vk: UInt16) {
        ml_stream_key(vk, true, 0)
        ml_stream_key(vk, false, 0)
    }

    /// 屏幕键盘打的字：回车、Tab 按按键发，其余按文字发（中文也行）
    static func type(_ text: String) {
        var pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            let bytes = Array(pending.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) { ml_stream_text($0.baseAddress, UInt32($0.count)) }
            }
            pending = ""
        }
        for ch in text {
            switch ch {
            case "\n", "\r", "\r\n": flush(); tap(0x0D)
            case "\t": flush(); tap(0x09)
            default: pending.append(ch)
            }
        }
        flush()
    }

    private static func clamp(_ value: CGFloat) -> Int16 {
        Int16(max(min(value.rounded(), CGFloat(Int16.max)), CGFloat(Int16.min)))
    }
}

/// 画面在视图里的实际区域（按显示层的填充方式），鼠标绝对位置要按它换算
enum PCVideoRect {
    static func content(bounds: CGRect, video: CGSize, gravity: AVLayerVideoGravity) -> CGRect {
        guard video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        switch gravity {
        case .resize:
            return bounds
        case .resizeAspectFill:
            let scale = max(bounds.width / video.width, bounds.height / video.height)
            let size = CGSize(width: video.width * scale, height: video.height * scale)
            return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        default:
            let scale = min(bounds.width / video.width, bounds.height / video.height)
            let size = CGSize(width: video.width * scale, height: video.height * scale)
            return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        }
    }
}

/// 滚动量换算：鼠标滚轮按"格"给，触控板按像素给
enum PCScroll {
    static func amount(delta: CGFloat, precise: Bool) -> Int {
        Int((precise ? delta * 4 : delta * 120).rounded())
    }
}

/// Mac 键码（Carbon kVK_*）/ USB HID 键码（iPad 外接键盘）→ Windows 虚拟键码。没有的键不转发
enum PCKeyMap {
    static func windowsKey(macKeyCode code: UInt16) -> UInt16? { table[code] }

    /// UIKey.keyCode 是 USB HID 用途码
    static func windowsKey(hidUsage usage: Int) -> UInt16? {
        switch usage {
        case 0x04...0x1D: return 0x41 + UInt16(usage - 0x04)            // A–Z
        case 0x1E...0x26: return 0x31 + UInt16(usage - 0x1E)            // 1–9
        case 0x27: return 0x30                                           // 0
        case 0x3A...0x45: return 0x70 + UInt16(usage - 0x3A)            // F1–F12
        default: return hidOthers[usage]
        }
    }

    /// 修饰键的 HID 码 → (虚拟键码, 修饰位)；左右 GUI（⌘ / Win）当 Windows 键
    static let hidModifiers: [Int: (vk: UInt16, flag: UInt8)] = [
        0xE0: (0xA2, 0x02), 0xE4: (0xA3, 0x02),   // Ctrl
        0xE1: (0xA0, 0x01), 0xE5: (0xA1, 0x01),   // Shift
        0xE2: (0xA4, 0x04), 0xE6: (0xA5, 0x04),   // Alt / Option
        0xE3: (0x5B, 0x08), 0xE7: (0x5C, 0x08),   // ⌘ → Win
    ]

    private static let hidOthers: [Int: UInt16] = [
        0x28: 0x0D, 0x58: 0x0D, 0x29: 0x1B, 0x2A: 0x08, 0x2B: 0x09, 0x2C: 0x20, 0x39: 0x14,   // 回车 Esc 退格 Tab 空格 Caps
        0x2D: 0xBD, 0x2E: 0xBB, 0x2F: 0xDB, 0x30: 0xDD, 0x31: 0xDC,                         // - = [ ] \
        0x33: 0xBA, 0x34: 0xDE, 0x35: 0xC0, 0x36: 0xBC, 0x37: 0xBE, 0x38: 0xBF,             // ; ' ` , . /
        0x4A: 0x24, 0x4B: 0x21, 0x4C: 0x2E, 0x4D: 0x23, 0x4E: 0x22,                         // Home PgUp Del End PgDn
        0x4F: 0x27, 0x50: 0x25, 0x51: 0x28, 0x52: 0x26,                                     // → ← ↓ ↑
    ]

    /// 修饰键本身（flagsChanged 事件里用）
    static let modifierKeys: [UInt16: (vk: UInt16, flag: UInt8)] = [
        0x38: (0xA0, 0x01), 0x3C: (0xA1, 0x01),   // Shift 左 / 右
        0x3B: (0xA2, 0x02), 0x3E: (0xA3, 0x02),   // Control
        0x3A: (0xA4, 0x04), 0x3D: (0xA5, 0x04),   // Option → Alt
    ]

    private static let table: [UInt16: UInt16] = {
        var t: [UInt16: UInt16] = [:]
        let letters: [(UInt16, Character)] = [
            (0x00, "A"), (0x0B, "B"), (0x08, "C"), (0x02, "D"), (0x0E, "E"), (0x03, "F"), (0x05, "G"), (0x04, "H"),
            (0x22, "I"), (0x26, "J"), (0x28, "K"), (0x25, "L"), (0x2E, "M"), (0x2D, "N"), (0x1F, "O"), (0x23, "P"),
            (0x0C, "Q"), (0x0F, "R"), (0x01, "S"), (0x11, "T"), (0x20, "U"), (0x09, "V"), (0x0D, "W"), (0x07, "X"),
            (0x10, "Y"), (0x06, "Z"),
        ]
        for (code, ch) in letters { t[code] = UInt16(ch.asciiValue!) }
        let digits: [UInt16] = [0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19]   // 0–9
        for (i, code) in digits.enumerated() { t[code] = 0x30 + UInt16(i) }
        let functionKeys: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]   // F1–F12
        for (i, code) in functionKeys.enumerated() { t[code] = 0x70 + UInt16(i) }
        let others: [UInt16: UInt16] = [
            0x24: 0x0D, 0x4C: 0x0D,   // Return、小键盘 Enter
            0x30: 0x09, 0x31: 0x20, 0x33: 0x08, 0x35: 0x1B, 0x39: 0x14,   // Tab 空格 退格 Esc CapsLock
            0x73: 0x24, 0x74: 0x21, 0x75: 0x2E, 0x77: 0x23, 0x79: 0x22,   // Home PgUp Delete End PgDn
            0x7B: 0x25, 0x7E: 0x26, 0x7C: 0x27, 0x7D: 0x28,               // 方向键
            0x18: 0xBB, 0x1B: 0xBD, 0x21: 0xDB, 0x1E: 0xDD, 0x2A: 0xDC,   // = - [ ] \
            0x29: 0xBA, 0x27: 0xDE, 0x2B: 0xBC, 0x2F: 0xBE, 0x2C: 0xBF, 0x32: 0xC0,   // ; ' , . / `
        ]
        t.merge(others) { $1 }
        return t
    }()
}
