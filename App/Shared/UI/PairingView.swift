import SwiftUI

/// 三步配对向导（说明书第 5 节）：选主机 → 账号 → PIN。
/// 从首页发现的主机进来时直接从第 2 步开始；破解机自动经 GoldHEN FTP 读出账号，用户只需要输入 PIN。
struct PairingView: View {
    var onPaired: (RegisteredHost) -> Void

    private enum Step { case host, account, pin }

    /// 选定的主机（发现或手动探测得到）
    private struct Target {
        var address: String
        var name: String
        var ps5: Bool
        var target: Int32
        var hostID: String?
    }

    private enum AccountState: Equatable {
        case loading
        case users([ConsoleAccounts.LocalUser])
        case manual(reason: String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var step: Step
    @State private var target: Target?
    @State private var address = ""
    @State private var accountState = AccountState.loading
    @State private var account: Data?
    @State private var accountLabel = ""
    @State private var manualAccount = ""
    @State private var pin = ""
    @State private var busy = false
    @State private var status = ""
    @State private var isError = false
    @State private var psnLogin = false
    #if os(tvOS)
    @State private var receiver = AccountTransfer.Receiver()
    #endif

    init(discovered: DiscoveredHost?, onPaired: @escaping (RegisteredHost) -> Void) {
        self.onPaired = onPaired
        if let d = discovered {
            _target = State(initialValue: Target(address: d.address, name: d.name, ps5: d.ps5, target: d.target, hostID: d.hostID))
            _step = State(initialValue: .account)
        } else {
            _step = State(initialValue: .host)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            header
            switch step {
            case .host: hostStep
            case .account: accountStep
            case .pin: pinStep
            }
            if !status.isEmpty {
                Text(status).foregroundStyle(isError ? .red : .secondary)
            }
            Spacer()
            Button("取消") { dismiss() }
        }
        .padding(.pagePadding)
        .sheetLayout(minWidth: 700, minHeight: 520)
        .onAppear { if step == .account { loadAccounts() } }
        #if !os(tvOS)
        .pageSheet(isPresented: $psnLogin) {
            PSNLoginView { id in
                psnLogin = false
                if let id {
                    HostStore.shared.psnAccountID = id
                    chooseAccount(id, label: String(localized: "PlayStation 账号"))
                }
            }
        }
        #endif
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(target.map { String(localized: "配对 \($0.name)") } ?? String(localized: "添加主机")).font(.largeTitle).bold()
            Text(stepTitle).foregroundStyle(.secondary)
        }
    }

    private var stepTitle: String {
        switch step {
        case .host: return String(localized: "第 1 步，共 3 步：找到主机")
        case .account: return String(localized: "第 2 步，共 3 步：选择账号")
        case .pin: return String(localized: "第 3 步，共 3 步：输入主机上显示的 PIN")
        }
    }

    // MARK: 第 1 步：手动添加时输入地址

    private var hostStep: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("首页没有自动出现的主机，可以在这里输入它的 IP 地址（主机 设置 → 网络 → 查看连接状态）。")
                .foregroundStyle(.secondary)
            TextField("例如 192.168.1.20", text: $address)
                .numericKeyboard(allowPunctuation: true)
            Button(busy ? String(localized: "正在查找…") : String(localized: "下一步")) { probeAddress() }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
        }
    }

    private func probeAddress() {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard Pairing.isValidAddress(address) else {
            return show(Pairing.Failure.badAddress.message, error: true)
        }
        busy = true
        show(String(localized: "正在查找主机…"), error: false)
        DispatchQueue.global(qos: .userInitiated).async {
            let probe = Pairing.probe(address: address)
            // PS4 不回应不同网段（远程：Tailscale / NAS 网关）的发现包。发现不到但串流端口 9295 能连上时，
            // 按 PS4 系统 8.0 以上继续（8.0 起配对协议相同；店里主机实测都在 9.0 以上）
            var remotePS4 = false
            if probe == nil {
                var raw = [Double](repeating: -1, count: 3)
                remotePS4 = ap_tcp_ping(address, 9295, 3, 800, &raw) && raw.contains { $0 >= 0 }
            }
            DispatchQueue.main.async {
                busy = false
                if probe == nil && remotePS4 {
                    target = Target(address: address, name: "PS4 \(address)", ps5: false, target: 1000, hostID: nil)
                    show("", error: false)
                    step = .account
                    loadAccounts()
                    return
                }
                guard let probe else {
                    return show(String(localized: "这个地址上没有找到主机：请确认主机已开机、已开启遥控游玩，并且和本机在同一个网络"), error: true)
                }
                target = Target(address: address, name: probe.name.isEmpty ? String(localized: "主机") : probe.name, ps5: probe.ps5,
                                target: probe.target, hostID: probe.hostID.isEmpty ? nil : probe.hostID)
                show("", error: false)
                step = .account
                loadAccounts()
            }
        }
    }

    // MARK: 第 2 步：账号

    @ViewBuilder
    private var accountStep: some View {
        switch accountState {
        case .loading:
            Text("正在从主机读取账号…").foregroundStyle(.secondary)
        case .users(let users):
            VStack(alignment: .leading, spacing: 20) {
                Text("选择主机上**当前登录**的用户：").foregroundStyle(.secondary)
                HStack(spacing: 30) {
                    ForEach(users) { user in
                        Button(user.name) { chooseAccount(user.accountID, label: user.name) }
                    }
                }
            }
        case .manual(let reason):
            VStack(alignment: .leading, spacing: 20) {
                Text(reason).foregroundStyle(.secondary)
                let saved = savedAccounts
                if !saved.isEmpty {
                    Text("使用已保存的账号：").foregroundStyle(.secondary)
                    HStack(spacing: 30) {
                        ForEach(saved, id: \.id) { item in
                            Button(item.label) { chooseAccount(item.id, label: item.label) }
                        }
                    }
                }
                #if os(tvOS)
                Text("正版主机：在 iPhone 上打开 ACPlay → 更多 → 发送账号到 Apple TV，登录 PlayStation 账号后选这台 Apple TV。")
                    .foregroundStyle(.secondary)
                    .onAppear {
                        receiver.start(name: "Apple TV") { id, label in chooseAccount(id, label: label) }
                    }
                    .onDisappear { receiver.stop() }
                #else
                Button("用 PlayStation 账号登录获取") { psnLogin = true }
                #endif
                TextField("或手动输入 Account ID（base64）", text: $manualAccount)
                HStack(spacing: 30) {
                    Button("下一步") {
                        guard let id = Pairing.parseAccountID(manualAccount) else {
                            return show(Pairing.Failure.badAccountID.message, error: true)
                        }
                        chooseAccount(id, label: String(localized: "手动输入的账号"))
                    }
                    .buttonStyle(.borderedProminent)
                    Button("重新读取") { loadAccounts() }
                }
            }
        }
    }

    /// 最近登录的 PSN 账号和其他主机用过的账号（同一个人在多台主机上通常用同一账号）
    private var savedAccounts: [(id: Data, label: String)] {
        HostStore.shared.knownAccounts()
    }

    private func loadAccounts() {
        guard let target else { return }
        accountState = .loading
        show("", error: false)
        Task {
            do {
                let users = try await ConsoleAccounts.fetchUsers(host: target.address)
                if users.count == 1 {
                    chooseAccount(users[0].accountID, label: users[0].name)
                } else {
                    accountState = .users(users)
                }
            } catch ConsoleAccounts.Failure.noUsers {
                accountState = .manual(reason: String(localized: "主机上没有读到已激活的账号。请先在主机上激活账号，或手动输入 Account ID。"))
            } catch {
                accountState = .manual(reason: String(localized: "没能自动读取账号。可以用 PlayStation 账号登录获取，或手动输入 Account ID。"))
            }
        }
    }

    private func chooseAccount(_ id: Data, label: String) {
        account = id
        accountLabel = label
        show("", error: false)
        step = .pin
    }

    // MARK: 第 3 步：PIN

    private var pinStep: some View {
        VStack(alignment: .leading, spacing: 24) {
            Group {
                if target?.ps5 == true {
                    Text("在主机上用\u{201C}\(accountLabel)\u{201D}登录，打开 设置 → 系统 → 遥控游玩 → 连接设备，屏幕上会显示 8 位数字（几分钟内有效，每次配对用新的）。")
                } else {
                    Text("在主机上用\u{201C}\(accountLabel)\u{201D}登录，打开 设置 → 遥控游玩连接设置 → 添加设备，屏幕上会显示 8 位数字。")
                }
            }
                .foregroundStyle(.secondary)
            TextField("8 位数字", text: $pin)
                .numericKeyboard()
            HStack(spacing: 30) {
                Button(busy ? String(localized: "配对中…") : String(localized: "配对")) { register() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                Button("换个账号") { step = .account; loadAccounts() }
                    .disabled(busy)
            }
            Group {
                if target?.ps5 == true {
                    Text("配对后请在主机 设置 → 系统 → 节能 → 待机模式中可用的功能 里，打开\u{201C}保持连接到互联网\u{201D}和\u{201C}支持通过网络开启 PS5\u{201D}，这样以后可以直接唤醒主机开玩。")
                } else {
                    Text("配对后请在主机 设置 → 省电设置 → 设定待机模式中可使用的功能 里，勾选\u{201C}保持连接到互联网\u{201D}和\u{201C}允许通过网络开启\u{201D}，这样以后可以直接唤醒主机开玩。")
                }
            }
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func register() {
        guard let target, let account else { return }
        guard let pinValue = Pairing.parsePIN(pin) else {
            return show(Pairing.Failure.badPIN.message, error: true)
        }
        busy = true
        show(String(localized: "正在配对 \(target.name)…"), error: false)
        attemptRegister(target: target, account: account, pin: pinValue, retriesLeft: 1)
    }

    /// PS4 刚打开"添加设备"页时，第一次配对请求常被拒（11-13 iPhone、11-14 远程两次实测：第一次失败、同一 PIN 第二次成功）。
    /// 被拒时用同一个 PIN 自动再试一次；PIN 真错的话第二次也会被拒，提示照常
    private func attemptRegister(target: Target, account: Data, pin pinValue: UInt32, retriesLeft: Int) {
        Pairing.register(address: target.address, target: target.target, ps5: target.ps5, name: target.name,
                         accountID: account, pin: pinValue) { result in
            if case .failure(.rejected) = result, retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    attemptRegister(target: target, account: account, pin: pinValue, retriesLeft: retriesLeft - 1)
                }
                return
            }
            busy = false
            switch result {
            case .success(var host):
                if host.hostID == nil { host.hostID = target.hostID }
                pin = ""
                onPaired(host)
            case .failure(let failure):
                show(failure.message, error: true)
            }
        }
    }

    private func show(_ text: String, error: Bool) {
        status = text
        isError = error
    }
}
