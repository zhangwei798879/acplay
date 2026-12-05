import SwiftUI

/// 反馈：写问题描述，用户同意后附带诊断信息，生成文件。
/// 接收端还没定（docs/STAGE2_PLAN.md 第 6 节），所以 iPhone/iPad/Mac 用系统分享发出去；
/// Apple TV 没有分享，显示在屏幕上并存在本机。
struct FeedbackView: View {
    var discovered: [DiscoveredHost] = []
    var context: String?
    var onDone: () -> Void

    @State private var note = ""
    @State private var includeDetails = false
    @State private var text: String?
    @State private var fileURL: URL?
    @State private var generating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("反馈").font(.title).bold()
            if let text {
                result(text)
            } else {
                Text("说说遇到了什么问题，例如\u{201C}战神里画面花屏\u{201D}\u{201C}配对时提示 PIN 不对\u{201D}。")
                    .foregroundStyle(.secondary)
                TextField("问题描述", text: $note, axis: .vertical)
                    .lineLimit(3...6)
                Toggle("附带诊断信息", isOn: $includeDetails)
                Text("包括设备型号、主机型号与固件、最近一次网络体检、最近 30 分钟的 App 日志。不包含账号和密钥。")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack(spacing: 24) {
                    Button(generating ? String(localized: "正在生成…") : String(localized: "生成反馈")) { generate() }
                        .buttonStyle(.borderedProminent)
                        .disabled(generating)
                    Button("取消") { onDone() }
                }
            }
        }
    }

    @ViewBuilder
    private func result(_ text: String) -> some View {
        #if os(tvOS)
        Text(fileURL == nil ? String(localized: "保存失败，请拍下下面的内容发给我们。") : String(localized: "已保存在这台 Apple TV 上。电视上暂时不能直接发送，可以拍下屏幕发给我们。"))
            .foregroundStyle(.secondary)
        ScrollView { Text(text).font(.system(size: 20, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading) }
            .frame(maxHeight: 520)
        Button("完成") { onDone() }
        #else
        Text("反馈已生成，可以发给我们（微信、邮件等）或存到文件。").foregroundStyle(.secondary)
        ScrollView { Text(text).font(.system(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
            .frame(maxHeight: 320)
        HStack(spacing: 24) {
            if let fileURL {
                ShareLink(item: fileURL) { Text("发送反馈文件") }
            }
            Button("完成") { onDone() }
        }
        #endif
    }

    private func generate() {
        generating = true
        let withDetails = includeDetails
        Task {
            let logs = withDetails ? await Task.detached(priority: .userInitiated) { Diagnostics.recentLogs(minutes: 30) }.value : []
            let built = Diagnostics.shared.build(note: note, includeDetails: withDetails, discovered: discovered,
                                                 context: context, logs: logs)
            fileURL = Diagnostics.shared.save(built)
            text = built
            generating = false
        }
    }
}
