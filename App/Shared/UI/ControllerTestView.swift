import Combine
import GameController
import SwiftUI

/// 手柄测试：按下的键高亮，摇杆位置、扳机力度、触摸板实时显示，可以测震动。
/// 按键图形用系统提供的 SF Symbols（GameController 的 sfSymbolsName），会随手柄型号变化，
/// 不使用任何主机厂商的商标图形。
struct ControllerTestView: View {
    var onDone: () -> Void

    @StateObject private var model = ControllerTestModel()
    @State private var showGuide = false

    var body: some View {
        #if os(tvOS)
        content
        #else
        // iPhone 横屏高度不够时整页可以上下滚，说明文字不会被截成"…"（11-28 西语截图发现）
        ScrollView(.vertical) { content }
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Label("手柄测试", systemImage: "gamecontroller.fill").font(.title).bold()
                Spacer()
                Button("完成") { onDone() }
            }
            if let pad = model.snapshot {
                // 宽屏（电视、iPad、Mac）名字和组合键说明排一行，省出高度给示意图；放不下（iPhone 竖屏）再上下排
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(pad.name).font(.headline)
                        if let battery = pad.battery { Text(battery).foregroundStyle(.secondary) }
                        Spacer(minLength: 24)
                        ComboHint(pad: pad)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text(pad.name).font(.headline)
                        if let battery = pad.battery { Text(battery).foregroundStyle(.secondary) }
                        ComboHint(pad: pad)
                    }
                }
                // 示意图按 720×420 画，窄屏（iPhone 竖着拿时）按宽度等比缩小
                GeometryReader { geo in
                    ControllerDiagram(pad: pad)
                        .scaleEffect(min(1, geo.size.width / 720), anchor: .top)
                        .frame(width: geo.size.width, alignment: .top)
                }
                .frame(height: 420)
                .frame(maxWidth: .infinity)
                HStack(spacing: 24) {
                    Button("测试震动") { model.vibrate() }
                        .buttonStyle(.borderedProminent)
                    if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
                }
                #if os(tvOS)
                Text("测试时手柄按键不会操作界面；按住 ○（或 B）2 秒，或按遥控器的返回键退出。")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            } else {
                Text("没有检测到手柄，按下面的步骤用蓝牙连接。").foregroundStyle(.secondary)
                PairingGuide()
            }
            if model.snapshot != nil {
                Button(showGuide ? String(localized: "收起连接说明") : String(localized: "怎么用蓝牙连接手柄？")) { showGuide.toggle() }
                if showGuide { PairingGuide() }
            }
        }
        .onAppear { model.start(onExit: onDone) }
        .onDisappear { model.stop() }
        #if os(tvOS)
        // 测试期间手柄输入不驱动界面，否则按 ○ 就会把页面关掉
        .background(ControllerCapture())
        .onExitCommand { onDone() }
        #endif
    }
}

@MainActor
final class ControllerTestModel: ObservableObject {
    struct ButtonState: Identifiable, Equatable {
        var id: String
        var label: String
        var symbol: String
        var pressed: Bool
    }

    struct Snapshot {
        var name: String
        var battery: String?
        var leftX: Float, leftY: Float, rightX: Float, rightY: Float
        var leftClick: Bool, rightClick: Bool
        var l2: Float, r2: Float
        var hasTouchpad: Bool
        var touch: CGPoint?
        var touchpadPressed: Bool
        var buttons: [ButtonState]

        func button(_ id: String) -> ButtonState? { buttons.first { $0.id == id } }
        /// 左上小键（Share/Create/视图）
        var share: ButtonState? { button("options") }
        /// 右上小键（Options/菜单）
        var options: ButtonState? { button("menu") }
    }

    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var status = ""
    private var timer: Timer?
    private var exitHoldStart: Date?
    private var onExit: (() -> Void)?

    func start(onExit: @escaping () -> Void) {
        self.onExit = onExit
        // 读状态比挂回调简单：30 次/秒足够看清按键
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func vibrate() {
        status = String(localized: "正在测试震动…")
        ControllerInput.testVibration { [weak self] in self?.status = $0 }
    }

    private func poll() {
        guard let controller = GCController.controllers().first(where: { $0.extendedGamepad != nil }),
              let pad = controller.extendedGamepad else {
            #if DEBUG
            // 调试：-AnyPlayFakeController YES 没有手柄时显示一个假手柄（截图检查布局用）
            if UserDefaults.standard.bool(forKey: "AnyPlayFakeController") { snapshot = Self.fake(); return }
            #endif
            snapshot = nil
            return
        }
        func item(_ id: String, _ element: GCControllerButtonInput?, fallback: String) -> ButtonState? {
            guard let element else { return nil }
            return ButtonState(id: id, label: element.localizedName ?? id,
                               symbol: element.sfSymbolsName ?? fallback, pressed: element.isPressed)
        }
        var buttons: [ButtonState?] = [
            item("a", pad.buttonA, fallback: "a.circle"),
            item("b", pad.buttonB, fallback: "b.circle"),
            item("x", pad.buttonX, fallback: "x.circle"),
            item("y", pad.buttonY, fallback: "y.circle"),
            item("up", pad.dpad.up, fallback: "dpad.up.filled"),
            item("down", pad.dpad.down, fallback: "dpad.down.filled"),
            item("left", pad.dpad.left, fallback: "dpad.left.filled"),
            item("right", pad.dpad.right, fallback: "dpad.right.filled"),
            item("l1", pad.leftShoulder, fallback: "l1.rectangle.roundedbottom"),
            item("r1", pad.rightShoulder, fallback: "r1.rectangle.roundedbottom"),
            item("l3", pad.leftThumbstickButton, fallback: "l.joystick.press.down"),
            item("r3", pad.rightThumbstickButton, fallback: "r.joystick.press.down"),
            item("menu", pad.buttonMenu, fallback: "line.3.horizontal.circle"),
            item("options", pad.buttonOptions, fallback: "ellipsis.circle"),
            item("home", pad.buttonHome, fallback: "house.circle"),
        ]
        var touch: CGPoint?
        var touchpadPressed = false
        let hasTouchpad = pad is GCDualSenseGamepad || pad is GCDualShockGamepad
        if let ds = pad as? GCDualSenseGamepad {
            buttons.append(item("touchpad", ds.touchpadButton, fallback: "rectangle.and.hand.point.up.left"))
            touchpadPressed = ds.touchpadButton.isPressed
            touch = Self.point(ds.touchpadPrimary)
        } else if let ds4 = pad as? GCDualShockGamepad {
            buttons.append(item("touchpad", ds4.touchpadButton, fallback: "rectangle.and.hand.point.up.left"))
            touchpadPressed = ds4.touchpadButton.isPressed
            touch = Self.point(ds4.touchpadPrimary)
        }

        // tvOS：按住 B/○ 2 秒退出（测试时手柄不驱动界面）
        if pad.buttonB.isPressed {
            if exitHoldStart == nil { exitHoldStart = Date() }
            if let start = exitHoldStart, Date().timeIntervalSince(start) > 2 {
                exitHoldStart = nil
                onExit?()
            }
        } else {
            exitHoldStart = nil
        }

        var battery: String?
        if let b = controller.battery {
            let level = Int((b.batteryLevel * 100).rounded())
            battery = b.batteryState == .charging
                ? String(localized: "电量 \(level)%（充电中）")
                : String(localized: "电量 \(level)%")
        }
        snapshot = Snapshot(
            name: controller.vendorName ?? String(localized: "手柄"), battery: battery,
            leftX: pad.leftThumbstick.xAxis.value, leftY: pad.leftThumbstick.yAxis.value,
            rightX: pad.rightThumbstick.xAxis.value, rightY: pad.rightThumbstick.yAxis.value,
            leftClick: pad.leftThumbstickButton?.isPressed ?? false,
            rightClick: pad.rightThumbstickButton?.isPressed ?? false,
            l2: pad.leftTrigger.value, r2: pad.rightTrigger.value,
            hasTouchpad: hasTouchpad, touch: touch, touchpadPressed: touchpadPressed,
            buttons: buttons.compactMap { $0 })
    }

    #if DEBUG
    private static func fake() -> Snapshot {
        func b(_ id: String, _ symbol: String, _ pressed: Bool = false) -> ButtonState {
            ButtonState(id: id, label: id, symbol: symbol, pressed: pressed)
        }
        return Snapshot(name: "DualSense Wireless Controller（模拟）", battery: "电量 80%",
                        leftX: 0.5, leftY: 0.3, rightX: -0.2, rightY: -0.6, leftClick: false, rightClick: false,
                        l2: 0.4, r2: 1, hasTouchpad: true, touch: CGPoint(x: 0.3, y: 0.5), touchpadPressed: false,
                        buttons: [b("a", "xmark.circle", true), b("b", "circle.circle"), b("x", "square.circle"),
                                  b("y", "triangle.circle"), b("up", "dpad.up.filled"), b("down", "dpad.down.filled"),
                                  b("left", "dpad.left.filled", true), b("right", "dpad.right.filled"),
                                  b("l1", "l1.rectangle.roundedbottom"), b("r1", "r1.rectangle.roundedbottom", true),
                                  b("l3", "l.joystick.press.down"), b("r3", "r.joystick.press.down"),
                                  b("menu", "line.3.horizontal.circle"), b("options", "ellipsis.circle"),
                                  b("home", "house.circle")])
    }
    #endif

    /// 触摸板坐标 -1…1 → 0…1；手指离开时系统报 (0,0)
    private static func point(_ pad: GCControllerDirectionPad) -> CGPoint? {
        let x = pad.xAxis.value, y = pad.yAxis.value
        guard x != 0 || y != 0 else { return nil }
        return CGPoint(x: CGFloat(x + 1) / 2, y: CGFloat(1 - (y + 1) / 2))
    }
}

/// 通用手柄示意图：外形是自己画的中性轮廓（不仿任何厂商的外观），
/// 每个键用系统给的 SF Symbols，按下高亮；摇杆、扳机、触摸板实时显示。
/// 在左右两个小键之间标出"同时短按 = PS 键"（Apple TV 不把手柄的 PS 键交给 App）
private struct ControllerDiagram: View {
    let pad: ControllerTestModel.Snapshot
    private let size = CGSize(width: 720, height: 420)

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 机身：中间一块 + 两个握把，不透明填充后合成一个整体（避免半透明重叠出接缝），通用外形
            ZStack {
                RoundedRectangle(cornerRadius: 96).frame(width: 560, height: 200).position(x: 360, y: 190)
                Capsule().frame(width: 150, height: 270).rotationEffect(.degrees(-22)).position(x: 168, y: 268)
                Capsule().frame(width: 150, height: 270).rotationEffect(.degrees(22)).position(x: 552, y: 268)
            }
            .foregroundStyle(LinearGradient(colors: [Color(red: 0.26, green: 0.26, blue: 0.36), Color(red: 0.11, green: 0.11, blue: 0.18)],
                                            startPoint: .top, endPoint: .bottom))
            .compositingGroup()
            .shadow(color: .black.opacity(0.5), radius: 18, y: 10)

            // 肩键、扳机
            TriggerBar(title: "L2", value: pad.l2).position(x: 170, y: 20)
            TriggerBar(title: "R2", value: pad.r2).position(x: 550, y: 20)
            glyph("l1", at: CGPoint(x: 150, y: 62))
            glyph("r1", at: CGPoint(x: 570, y: 62))

            // 左：方向键；右：四个功能键
            glyph("up", at: CGPoint(x: 165, y: 140)); glyph("down", at: CGPoint(x: 165, y: 220))
            glyph("left", at: CGPoint(x: 125, y: 180)); glyph("right", at: CGPoint(x: 205, y: 180))
            glyph("y", at: CGPoint(x: 555, y: 140)); glyph("a", at: CGPoint(x: 555, y: 220))
            glyph("x", at: CGPoint(x: 515, y: 180)); glyph("b", at: CGPoint(x: 595, y: 180))

            // 中间：触摸板、两个小键、主页键
            if pad.hasTouchpad {
                TouchpadView(point: pad.touch, pressed: pad.touchpadPressed).position(x: 360, y: 150)
            }
            glyph("options", at: CGPoint(x: 245, y: 115))
            glyph("menu", at: CGPoint(x: 475, y: 115))
            glyph("home", at: CGPoint(x: 360, y: 255), highlight: comboPressed)

            // 摇杆
            StickView(title: String(localized: "左摇杆"), x: pad.leftX, y: pad.leftY, pressed: pad.leftClick)
                .position(x: 265, y: 330)
            StickView(title: String(localized: "右摇杆"), x: pad.rightX, y: pad.rightY, pressed: pad.rightClick)
                .position(x: 455, y: 330)
        }
        .frame(width: size.width, height: size.height)
    }

    /// 两个小键同时按下：串流时就是 PS 键
    private var comboPressed: Bool { (pad.share?.pressed ?? false) && (pad.options?.pressed ?? false) }

    @ViewBuilder
    private func glyph(_ id: String, at point: CGPoint, highlight: Bool = false) -> some View {
        if let button = pad.button(id) {
            let on = button.pressed || highlight
            Image(systemName: button.symbol)
                .font(.system(size: 26))
                .frame(width: 46, height: 46)
                .background(on ? Theme.accent : Color.white.opacity(0.12), in: Circle())
                .shadow(color: on ? Theme.accent.opacity(0.8) : .clear, radius: 10)
                .foregroundStyle(on ? .white : .primary)
                .position(point)
                .accessibilityLabel(button.label)
        }
    }
}

/// 蓝牙连接手柄的步骤：先让手柄进入配对状态，再在本机蓝牙设置里选它
private struct PairingGuide: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("1. 让手柄进入配对状态（指示灯快速闪烁）：").bold()
            Text("· PS5 手柄：同时按住 Create（左上小键）和 PS 键约 3 秒")
            Text("· PS4 手柄：同时按住 Share（左上小键）和 PS 键约 3 秒")
            Text("· Xbox 手柄：先按 Xbox 键开机，再按住顶部的配对键约 3 秒")
            Text("· Switch Pro 手柄：按住顶部的同步键约 3 秒")
            Text("2. 在本机蓝牙设置里点手柄的名字：").bold()
            #if os(tvOS)
            Text("Apple TV：设置 → 遥控器与设备 → 蓝牙")
            #elseif os(macOS)
            Text("Mac：系统设置 → 蓝牙")
            #else
            Text("iPhone / iPad：设置 → 蓝牙")
            #endif
            Text("提示：手柄连到本机后会和原来的主机断开；回到主机上玩时，用数据线把手柄插到主机上按一下 PS 键即可。")
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)   // 长句换行，不截断
        .padding(16)
        .glassPanel(cornerRadius: 18)
    }
}

private struct StickView: View {
    let title: String
    let x: Float, y: Float
    let pressed: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().stroke(Color.secondary, lineWidth: 2)
                Circle().fill(pressed ? Color.accentColor : Color.primary)
                    .frame(width: 22, height: 22)
                    .offset(x: CGFloat(x) * 34, y: CGFloat(-y) * 34)
            }
            .frame(width: 90, height: 90)
            Text(title).font(.caption)
            Text(String(format: "%.2f, %.2f", x, y)).font(.caption2.monospaced()).foregroundStyle(.secondary)
        }
    }
}

/// 组合键说明：放在示意图上方单独一行（放在图里时 Apple TV 字大，盖住了 L1/R1，用户实拍）
private struct ComboHint: View {
    let pad: ControllerTestModel.Snapshot

    private var pressed: Bool { (pad.share?.pressed ?? false) && (pad.options?.pressed ?? false) }

    var body: some View {
        HStack(spacing: 6) {
            if let share = pad.share { Image(systemName: share.symbol) }
            Text("+")
            if let options = pad.options { Image(systemName: options.symbol) }
            Text("同时短按 = PS 键，按住 1 秒 = 串流菜单")
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(pressed ? Theme.accent : Color.white.opacity(0.12), in: Capsule())
        .foregroundStyle(pressed ? .white : .primary)
    }
}

private struct TriggerBar: View {
    let title: String
    let value: Float

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.caption.monospaced()).lineLimit(1).fixedSize()   // tvOS 字大，固定宽度会把 L2 折成两行
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.25))
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor)
                    .frame(width: CGFloat(value) * 120)
            }
            .frame(width: 120, height: 12)
            Text("\(Int((value * 100).rounded()))%").font(.caption2.monospaced()).lineLimit(1).fixedSize()
        }
    }
}

private struct TouchpadView: View {
    let point: CGPoint?
    let pressed: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(pressed ? Color.accentColor.opacity(0.4) : Color.secondary.opacity(0.2))
                if let point {
                    Circle().fill(Color.primary).frame(width: 16, height: 16)
                        .offset(x: point.x * 144, y: point.y * 64)
                }
            }
            .frame(width: 160, height: 80)
            Text("触摸板").font(.caption)
        }
    }
}

#if os(tvOS)
/// 让 GCEventViewController 接管手柄事件但不驱动界面（与串流页同一做法）
private struct ControllerCapture: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> GCEventViewController {
        let controller = GCEventViewController()
        controller.controllerUserInteractionEnabled = false
        return controller
    }
    func updateUIViewController(_ controller: GCEventViewController, context: Context) {}
}
#endif
