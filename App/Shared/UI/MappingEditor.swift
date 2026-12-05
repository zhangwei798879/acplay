import SwiftUI

/// 串流菜单里的按键映射编辑（说明书第 5 节，免费功能）。
/// 识别到当前游戏时可以只给这个游戏用，否则保存为这台主机通用。
struct MappingEditor: View {
    @ObservedObject var session: StreamSession
    var onDone: () -> Void

    @State private var draft = ButtonMapping.default
    @State private var forGame = false
    @State private var swapFrom = PadButton.cross
    @State private var swapTo = PadButton.circle

    private static let deadzones: [Double] = [0, 0.05, 0.1, 0.15, 0.2]
    private static let thresholds: [Double] = [0, 0.1, 0.2, 0.3]

    /// 电视上控件大，内容超过一屏；放进滚动视图，焦点移到下面时自动滚动，"保存"才够得着
    var body: some View {
        ScrollView(.vertical) { form }
            .scrollClipDisabled()
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("按键映射").font(.title).bold()

            if let game = session.game {
                Picker("适用范围", selection: $forGame) {
                    Text("只用于\u{201C}\(game.name.isEmpty ? game.titleID : game.name)\u{201D}").tag(true)
                    Text("这台主机所有游戏").tag(false)
                }
                .labeled("适用范围")
            } else {
                Text("没有识别到当前游戏，保存后用于这台主机的所有游戏")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            HStack(spacing: 16) {
                ForEach(ButtonMapping.presets) { preset in
                    Button(preset.name) { draft = preset.mapping }
                }
            }

            HStack(spacing: 16) {
                Picker("交换", selection: $swapFrom) {
                    ForEach(PadButton.mappable) { Text($0.label).tag($0) }
                }
                Picker("和", selection: $swapTo) {
                    ForEach(PadButton.mappable) { Text($0.label).tag($0) }
                }
                Button("加入") { draft.addSwap(swapFrom, swapTo) }
                    .disabled(swapFrom == swapTo)
            }
            .pickerStyle(.menu)

            ForEach(Array(draft.swaps.enumerated()), id: \.offset) { index, pair in
                HStack(spacing: 16) {
                    Text(pair.map(\.label).joined(separator: " ↔ "))
                    Button("移除") { draft.swaps.remove(at: index) }
                }
            }

            Toggle("左右摇杆互换", isOn: $draft.swapSticks)
            Toggle("左摇杆上下反转", isOn: $draft.invertLeftY)
            Toggle("右摇杆上下反转（视角）", isOn: $draft.invertRightY)
            Picker("摇杆死区", selection: $draft.stickDeadzone) {
                ForEach(Self.deadzones, id: \.self) { Text($0 == 0 ? String(localized: "关") : "\(Int($0 * 100))%").tag($0) }
            }
            .labeled("摇杆死区")
            Picker("扳机阈值", selection: $draft.triggerThreshold) {
                ForEach(Self.thresholds, id: \.self) { Text($0 == 0 ? String(localized: "关") : "\(Int($0 * 100))%").tag($0) }
            }
            .labeled("扳机阈值")

            HStack(spacing: 24) {
                Button("保存") {
                    session.saveMapping(draft, forGame: forGame)
                    onDone()
                }
                .buttonStyle(.borderedProminent)
                Button("取消") { onDone() }
            }
        }
        .pickerStyle(.segmented)
        .onAppear {
            draft = session.mapping
            forGame = session.gameHasOwnMapping
        }
    }
}
