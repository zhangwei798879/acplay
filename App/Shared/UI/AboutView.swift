import SwiftUI

/// 关于：版本、开源许可（AGPL-3.0，含 chiaki-ng）、源代码地址、第三方许可全文
struct AboutView: View {
    var onDone: () -> Void

    /// 仓库公开后填上（AGPL 要求向用户提供源代码）；上架前必须有
    static let sourceURL: String? = nil

    @State private var showLicenses = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("关于 ACPlay").font(.title).bold()
            Text("版本 \(Diagnostics.appVersion)").foregroundStyle(.secondary)
            Text("ACPlay 是开源软件，以 GNU Affero 通用公共许可证 3.0（AGPL-3.0）发布。串流协议基于开源项目 chiaki-ng。")
            Text(Self.sourceURL.map { String(localized: "源代码：\($0)") } ?? String(localized: "源代码将在正式发布时公开。"))
                .foregroundStyle(.secondary)
            Text("ACPlay 与 Sony Interactive Entertainment 无关，也未获其认可。PlayStation、PS4、PS5 是其各自所有者的商标。")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 24) {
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
