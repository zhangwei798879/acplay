import Foundation

/// 手柄按键（与 chiaki controller.h 的按键位一致）
enum PadButton: Int, Codable, CaseIterable, Identifiable {
    case cross = 0, circle, square, triangle
    case left, right, up, down
    case l1, r1, l3, r3
    case options, share, touchpad, ps

    var id: Int { rawValue }
    var bit: UInt32 { 1 << UInt32(rawValue) }

    /// 界面上显示的名字（按键符号，不用 Sony 商标）
    var label: String {
        switch self {
        case .cross: return "✕"
        case .circle: return "○"
        case .square: return "□"
        case .triangle: return "△"
        case .left: return String(localized: "方向左")
        case .right: return String(localized: "方向右")
        case .up: return String(localized: "方向上")
        case .down: return String(localized: "方向下")
        case .l1: return "L1"
        case .r1: return "R1"
        case .l3: return "L3"
        case .r3: return "R3"
        case .options: return "Options"
        case .share: return "Share"
        case .touchpad: return String(localized: "触摸板按下")
        case .ps: return "PS"
        }
    }

    /// 可以参与交换的按键（PS 键留给系统组合键，不让换）
    static var mappable: [PadButton] { allCases.filter { $0 != .ps } }
}

/// 一套按键映射（说明书第 5 节：交换按键、摇杆死区、反转 Y 轴、扳机阈值、预设模板；免费）
struct ButtonMapping: Codable, Equatable {
    /// 两两交换的按键对
    var swaps: [[PadButton]] = []
    var swapSticks = false
    var invertLeftY = false
    var invertRightY = false
    /// 摇杆死区，0–0.3（摇杆推到这个比例以内视为不动，外侧重新拉伸到满幅）
    var stickDeadzone = 0.0
    /// 扳机阈值，0–0.5（低于这个比例视为没按）
    var triggerThreshold = 0.0

    static let `default` = ButtonMapping()

    var isDefault: Bool { self == .default }

    struct Preset: Identifiable {
        var id: String { name }
        var name: String
        var mapping: ButtonMapping
    }

    static let presets: [Preset] = [
        Preset(name: String(localized: "默认"), mapping: .default),
        Preset(name: String(localized: "交换 ✕ 和 ○"), mapping: ButtonMapping(swaps: [[.cross, .circle]])),
        Preset(name: String(localized: "左右摇杆互换"), mapping: ButtonMapping(swapSticks: true)),
        Preset(name: String(localized: "视角上下反转"), mapping: ButtonMapping(invertRightY: true)),
        Preset(name: String(localized: "摇杆防漂移"), mapping: ButtonMapping(stickDeadzone: 0.12)),
    ]

    /// 加一对交换；已在别的对里的按键先移出，保证每个键最多出现一次
    mutating func addSwap(_ a: PadButton, _ b: PadButton) {
        guard a != b else { return }
        swaps.removeAll { $0.contains(a) || $0.contains(b) }
        swaps.append([a, b])
    }

    func apply(to input: APControllerState) -> APControllerState {
        var s = input

        if !swaps.isEmpty {
            var buttons = input.buttons
            for pair in swaps where pair.count == 2 {
                let (a, b) = (pair[0].bit, pair[1].bit)
                let aPressed = input.buttons & a != 0, bPressed = input.buttons & b != 0
                buttons &= ~(a | b)
                if aPressed { buttons |= b }
                if bPressed { buttons |= a }
            }
            s.buttons = buttons
        }

        if swapSticks {
            (s.left_x, s.right_x) = (s.right_x, s.left_x)
            (s.left_y, s.right_y) = (s.right_y, s.left_y)
        }
        (s.left_x, s.left_y) = Self.deadzone(s.left_x, s.left_y, stickDeadzone)
        (s.right_x, s.right_y) = Self.deadzone(s.right_x, s.right_y, stickDeadzone)
        if invertLeftY { s.left_y = Self.negate(s.left_y) }
        if invertRightY { s.right_y = Self.negate(s.right_y) }

        if triggerThreshold > 0 {
            let cut = UInt8(clamping: Int((triggerThreshold * 255).rounded()))
            if s.l2 < cut { s.l2 = 0 }
            if s.r2 < cut { s.r2 = 0 }
        }
        return s
    }

    /// 圆形死区：推动幅度在死区内归零，外侧按比例拉伸到满幅，方向不变
    static func deadzone(_ x: Int16, _ y: Int16, _ zone: Double) -> (Int16, Int16) {
        guard zone > 0 else { return (x, y) }
        let fx = Double(x) / 32767, fy = Double(y) / 32767
        let magnitude = min(1, (fx * fx + fy * fy).squareRoot())
        guard magnitude > zone else { return (0, 0) }
        let scale = (magnitude - zone) / (1 - zone) / magnitude
        return (Int16(clamping: Int((fx * scale * 32767).rounded())),
                Int16(clamping: Int((fy * scale * 32767).rounded())))
    }

    private static func negate(_ v: Int16) -> Int16 { v == .min ? .max : -v }
}

/// 映射按"主机 + 游戏"保存；游戏没有单独设置时用主机的通用设置
final class MappingStore {
    static let shared = MappingStore(defaults: .standard)

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// 优先用这个游戏的设置，其次主机通用，最后默认
    func resolve(hostID: String, titleID: String?) -> ButtonMapping {
        if let titleID, let m = load(key(hostID, titleID)) { return m }
        return load(key(hostID, nil)) ?? .default
    }

    func mapping(hostID: String, titleID: String?) -> ButtonMapping? {
        load(key(hostID, titleID))
    }

    func set(_ mapping: ButtonMapping?, hostID: String, titleID: String?) {
        let k = key(hostID, titleID)
        if let mapping, !mapping.isDefault || titleID != nil {
            defaults.set(try? JSONEncoder().encode(mapping), forKey: k)
        } else {
            defaults.removeObject(forKey: k)
        }
    }

    func removeAll(hostID: String) {
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix("mapping.\(hostID).") {
            defaults.removeObject(forKey: k)
        }
    }

    private func load(_ key: String) -> ButtonMapping? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ButtonMapping.self, from: $0) }
    }

    private func key(_ hostID: String, _ titleID: String?) -> String {
        "mapping.\(hostID).\(titleID ?? "*")"
    }
}
