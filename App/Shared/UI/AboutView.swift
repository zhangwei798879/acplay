import SwiftUI

/// 关于：版本、开源许可（AGPL-3.0，含 chiaki-ng）、源代码地址、第三方许可全文
struct AboutView: View {
    var onDone: () -> Void

    /// 公开源代码（AGPL 要求向用户提供源代码；12-05 仓库已公开）
    static let sourceURL = "https://github.com/zhangwei798879/acplay"
    /// 隐私政策、支持页（GitHub Pages，英 / 法 / 西 / 中各一份；按界面语言打开对应页面）
    private static let site = "https://zhangwei798879.github.io/acplay/"

    private static func page(_ name: String) -> URL {
        let lang = Bundle.main.preferredLocalizations.first ?? "en"
        let suffix = lang.hasPrefix("fr") ? "-fr" : lang.hasPrefix("es") ? "-es" : lang.hasPrefix("zh") ? "-zh" : ""
        return URL(string: site + name + suffix + ".html")!
    }

    @State private var showLicenses = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("关于 ACPlay").font(.title).bold()
            Text("版本 \(Diagnostics.appVersion)").foregroundStyle(.secondary)
            Text("ACPlay 是开源软件，以 GNU Affero 通用公共许可证 3.0（AGPL-3.0）发布。串流协议基于开源项目 chiaki-ng。")
            Text("源代码已公开：\(Self.sourceURL)")
                .foregroundStyle(.secondary)
            #if os(tvOS)
            // Apple TV 没有浏览器，直接显示网址
            Text("隐私政策：\(Self.page("privacy").absoluteString)").font(.footnote).foregroundStyle(.secondary)
            Text("支持：\(Self.page("support").absoluteString)").font(.footnote).foregroundStyle(.secondary)
            #endif
            Text("ACPlay 与 Sony Interactive Entertainment 无关，也未获其认可。PlayStation、PS4、PS5 是其各自所有者的商标。")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 24) {
                #if !os(tvOS)
                Link("隐私政策", destination: Self.page("privacy"))
                Link("支持", destination: Self.page("support"))
                #endif
                Button("开源许可") { showLicenses = true }
                Button("完成") { onDone() }
            }
        }
        .pageSheet(isPresented: $showLicenses) {
            LicensesView { showLicenses = false }
        }
    }
}

/// 第三方许可全文，按行懒加载（全文约 6 万字，一次性放进一个 Text 在电视上会卡）
private struct LicensesView: View {
    var onDone: () -> Void
    private let lines: [String] = {
        guard let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [String(localized: "（许可文件缺失）")] }
        return text.components(separatedBy: "\n")
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button("完成") { onDone() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : line).font(.system(.footnote, design: .monospaced))
                    }
                }
                #if os(tvOS)
                .focusable()   // 让遥控器 / 手柄能滚动
                #endif
            }
        }
        .padding(.pagePadding)
    }
}
