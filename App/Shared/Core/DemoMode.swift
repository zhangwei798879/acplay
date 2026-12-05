#if DEBUG
import Foundation

/// 商店截图用的演示模式（11-28，只在调试版）：启动参数 -AnyPlayDemo YES。
/// 放两台已配对的假主机：客厅 PS5 开机、卧室 PS4 待机；主机名跟着界面语言走。只在内存里，不碰钥匙串，
/// 不扫描网络（发现结果固定），所以截图不依赖网络和真主机。配合 -AnyPlayOpenSheet hostInfo / pair、
/// -AnyPlayOpenControllerTest YES、-AppleLanguages "(en)" 出各页面。截图里不出现主机系统界面和游戏画面
enum DemoMode {
    @MainActor static var discovered: [DiscoveredHost]?

    @MainActor static func install() {
        let names = localizedNames()
        let ps5 = RegisteredHost(hostID: "A0B1C2D3E4F5", address: "192.168.1.20", name: names.0, ps5: true, target: 1_000_100,
                                 registKey: Data(repeating: 1, count: 16), rpKey: Data(count: 16), accountID: Data(count: 8))
        let ps4 = RegisteredHost(hostID: "B1C2D3E4F5A6", address: "192.168.1.21", name: names.1, ps5: false, target: 1000,
                                 registKey: Data(repeating: 2, count: 16), rpKey: Data(count: 16), accountID: Data(count: 8))
        HostStore.shared = HostStore(secrets: MemorySecretStore())
        HostStore.shared.save(ps5)
        HostStore.shared.save(ps4)
        let now = Date.distantFuture   // 永不过期
        discovered = [
            DiscoveredHost(hostID: "A0B1C2D3E4F5", address: "192.168.1.20", name: names.0, firmware: "10010001",
                           ps5: true, standby: false, target: 1_000_100, lastSeen: now),
            DiscoveredHost(hostID: "B1C2D3E4F5A6", address: "192.168.1.21", name: names.1, firmware: "11000001",
                           ps5: false, standby: true, target: 1000, lastSeen: now),
        ]
    }

    private static func localizedNames() -> (String, String) {
        switch Bundle.main.preferredLocalizations.first ?? "en" {
        case let l where l.hasPrefix("fr"): ("Salon", "Chambre")
        case let l where l.hasPrefix("es"): ("Sala", "Habitación")
        case let l where l.hasPrefix("zh"): ("客厅", "卧室")
        default: ("Living Room", "Bedroom")
        }
    }
}
#endif
