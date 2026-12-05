#if !os(tvOS)
import SwiftUI

/// iPhone/iPad/Mac：把 PSN Account ID 发给正在配对的 Apple TV
struct SendAccountView: View {
    var onDone: () -> Void

    @StateObject private var browser = AccountTransfer.Browser()
    @State private var account: (id: Data, label: String)?
    @State private var psnLogin = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("发送账号到 Apple TV").font(.title2).bold()
            Text("先在 Apple TV 上开始配对，停在\u{201C}选择账号\u{201D}这一步。")
                .foregroundStyle(.secondary)

            // 先找电视，不需要先登录
            if browser.targets.isEmpty {
                Text("正在寻找等待中的 Apple TV…").foregroundStyle(.secondary)
            }
            #if DEBUG
            Text(browser.debugState).font(.caption2).foregroundStyle(.secondary)
            #endif
            if let problem = browser.problem {
                Text(problem).font(.footnote).foregroundStyle(.orange)
            }

            if let account {
                Text("要发送的账号：\(account.label)")
                ForEach(browser.targets) { target in
                    Button(target.name) { send(account, to: target) }
                }
            } else {
                ForEach(HostStore.shared.knownAccounts(), id: \.id) { item in
                    Button(item.label) { account = item }
                }
                Button("用 PlayStation 账号登录获取") { psnLogin = true }
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            Button("完成") { onDone() }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
        .pageSheet(isPresented: $psnLogin) {
            PSNLoginView { id in
                psnLogin = false
                if let id {
                    HostStore.shared.psnAccountID = id
                    account = (id, String(localized: "PlayStation 账号"))
                }
            }
        }
    }

    private func send(_ account: (id: Data, label: String), to target: AccountTransfer.Browser.Target) {
        status = String(localized: "正在发送…")
        Task {
            do {
                try await AccountTransfer.send(.init(accountID: account.id.base64EncodedString(), label: account.label), to: target.endpoint)
                status = String(localized: "已发送，请在 Apple TV 上继续输入 PIN")
            } catch {
                status = String(localized: "发送失败，请确认 Apple TV 还停在\u{201C}选择账号\u{201D}这一步")
            }
        }
    }
}
#endif
