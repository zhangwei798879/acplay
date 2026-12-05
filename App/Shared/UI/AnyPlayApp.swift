import SwiftUI

@main
struct AnyPlayApp: App {
    init() {
        Log.installChiakiForwarding()
        // 阶段 1 曾把 Account ID 存在 UserDefaults，清掉
        UserDefaults.standard.removeObject(forKey: "pairing.accountID")
        #if DEBUG
        // 商店截图用的演示模式：-AnyPlayDemo YES 放两台假主机（只在内存里，不扫描网络），见 DemoMode
        if UserDefaults.standard.bool(forKey: "AnyPlayDemo") { DemoMode.install() }
        // 在家配合 Tools/fakehost 测首页：-AnyPlayTestHost <IP> 放一台假的已配对主机（只在内存里）
        if let address = UserDefaults.standard.string(forKey: "AnyPlayTestHost") {
            HostStore.shared = HostStore(secrets: MemorySecretStore())
            HostStore.shared.save(RegisteredHost(hostID: "0A1B2C3D4E5F", address: address, name: "模拟PS4", ps5: false,
                                                 target: 1000, registKey: Data("1a2b3c4d".utf8) + Data(count: 8), rpKey: Data(count: 16),
                                                 accountID: Data(count: 8)))
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

struct RootView: View {
    var body: some View {
        HomeView()
            #if DEBUG && os(iOS)
            // 演示模式截图不要状态栏（真机状态栏的时间、日期跟着系统语言，和截图语言对不上）
            .statusBarHidden(UserDefaults.standard.bool(forKey: "AnyPlayDemo"))
            #endif
            .task { ProStore.shared.start() }   // 读 Pro 权益、监听新交易（家人共享、退款、其他设备购买）
            .preferredColorScheme(.dark)   // 界面按暗色设计；Mac 系统是浅色模式时也保持深色
    }
}
