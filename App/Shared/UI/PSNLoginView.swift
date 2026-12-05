#if !os(tvOS)
import SwiftUI
import WebKit

/// PlayStation Network 登录页（Apple TV 没有网页组件，只在 iPhone/iPad/Mac 上提供）。
/// 登录成功后拦下跳转、换取 Account ID；令牌用完即丢，不保存。
struct PSNLoginView: View {
    var onResult: (Data?) -> Void

    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("用 PlayStation 账号登录").font(.headline)
                Spacer()
                Button("取消") { onResult(nil) }
            }
            Text("只用来读取 Account ID，ACPlay 不保存你的密码和登录凭证。")
                .font(.footnote).foregroundStyle(.secondary)
            // 账号开了通行密钥（passkey）时，索尼页面提示"不支持密钥"并改用跨设备登录：显示二维码 + 6 位数字。
            // App 内嵌网页按系统规定用不了别家网站的通行密钥（WKWebView / Android WebView 都一样），无法绕过；
            // 11-16 用户实测：手机扫码后还要在手机上输入二维码下的数字才能完成，只扫码会失败
            Label("页面出现二维码时：用手机扫码后，还要在手机上输入二维码下面的数字才能完成登录（只扫码会失败）。也可以用账号密码登录。",
                  systemImage: "exclamationmark.circle")
                .font(.callout).foregroundStyle(.orange)
            if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
            WebView(url: PSNLogin.loginURL()) { code in
                status = String(localized: "正在读取 Account ID…")
                Task {
                    do {
                        onResult(try await PSNLogin.fetchAccountID(code: code))
                    } catch {
                        status = String(localized: "读取失败，请重试")
                    }
                }
            }
        }
        .padding()
        .frame(minWidth: 480, minHeight: 600)
    }
}

#if os(macOS)
private struct WebView: NSViewRepresentable {
    let url: URL
    var onCode: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }
    func makeNSView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct WebView: UIViewRepresentable {
    let url: URL
    var onCode: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }
    func makeUIView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif

private extension WebView {
    func make(_ coordinator: Coordinator) -> WKWebView {
        // 不用持久化的网站数据：每次都是干净的登录，退出后不留 Cookie
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        view.load(URLRequest(url: url))
        return view
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onCode: (String) -> Void
        private var done = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        /// 扫码登录完成时 Sony 页面会开新窗口/新标签继续（window.open / target=_blank）；
        /// 不处理的话 WKWebView 直接丢掉这一步，扫码"从未成功"。改为在当前页里打开
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            Log.core.info("psn popup \(action.request.url?.absoluteString ?? "-", privacy: .public)")
            if action.targetFrame == nil, action.request.url != nil { webView.load(action.request) }
            return nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Log.core.info("psn nav fail \(error.localizedDescription, privacy: .public)")
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            #if DEBUG
            // 调试：记下每一步跳转（只记主机和路径，不记参数里的令牌）
            if let url = action.request.url {
                Log.core.info("psn nav \(url.host ?? "-", privacy: .public)\(url.path, privacy: .public) frame=\(action.targetFrame?.isMainFrame == true ? "main" : "sub", privacy: .public)")
            }
            #endif
            if let url = action.request.url, let code = PSNLogin.authorizationCode(from: url) {
                decisionHandler(.cancel)
                guard !done else { return }
                done = true
                onCode(code)
                return
            }
            decisionHandler(.allow)
        }
    }
}
#endif
