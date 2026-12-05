#if os(iOS)
import UIKit
#endif
import Foundation

/// 每台主机的非敏感设置（画质等），存 UserDefaults。按键映射等后续字段在 M5/M6 加入。
struct HostPreferences: Codable, Equatable {
    var height = 1080
    var fps = 60
    /// 状态条（延迟、帧率等）默认关：正式版界面干净，需要时在串流菜单里打开（上架清单第 6 项，11-20）
    var showOverlay = false
    var sleepOnExit = false
    /// 串流电脑时的触控方式：true = 直接点（手指点哪就点哪），false = 触控板；nil = 按设备默认
    var directTouch: Bool?

    init() {}

    /// iPad 屏幕大，默认直接点；iPhone 屏幕小，默认触控板（点小按钮更准）
    static func defaultDirectTouch(isPad: Bool) -> Bool { isPad }

    func usesDirectTouch(isPad: Bool) -> Bool { directTouch ?? Self.defaultDirectTouch(isPad: isPad) }

    /// 新增字段要能读旧数据
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 1080
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        showOverlay = try c.decodeIfPresent(Bool.self, forKey: .showOverlay) ?? false
        sleepOnExit = try c.decodeIfPresent(Bool.self, forKey: .sleepOnExit) ?? false
        directTouch = try c.decodeIfPresent(Bool.self, forKey: .directTouch)
    }
}

/// 画面填充模式，按本机记住（说明书第 5 节：解决非 16:9 屏幕的黑边）
enum FillMode: String, CaseIterable, Codable {
    case fit, fill, stretch

    var label: String {
        switch self {
        case .fit: return String(localized: "完整显示")
        case .fill: return String(localized: "填满裁切")
        case .stretch: return String(localized: "拉伸")
        }
    }
}

final class PreferencesStore {
    static let shared = PreferencesStore(defaults: .standard)

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func preferences(for hostID: String) -> HostPreferences {
        guard let data = defaults.data(forKey: key(hostID)),
              let prefs = try? JSONDecoder().decode(HostPreferences.self, from: data) else { return HostPreferences() }
        return prefs
    }

    func set(_ prefs: HostPreferences, for hostID: String) {
        defaults.set(try? JSONEncoder().encode(prefs), forKey: key(hostID))
    }

    func remove(hostID: String) {
        defaults.removeObject(forKey: key(hostID))
    }

    private func key(_ hostID: String) -> String { "host.\(hostID).prefs" }

    /// 延迟测试：按键时画面角落亮白块（本机绘制，不经过主机），按本机记住
    var latencyEcho: Bool {
        get { defaults.bool(forKey: "debug.latencyEcho") }
        set { defaults.set(newValue, forKey: "debug.latencyEcho") }
    }

    /// 没选过时：iPhone 屏幕比 16:9 长，"完整显示"左右留黑边（用户实测想要全屏），默认填满；其他设备完整显示
    static var defaultFillMode: FillMode {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? .fill : .fit
        #else
        .fit
        #endif
    }

    var fillMode: FillMode {
        get { defaults.string(forKey: "display.fillMode").flatMap(FillMode.init) ?? Self.defaultFillMode }
        set { defaults.set(newValue.rawValue, forKey: "display.fillMode") }
    }
}
