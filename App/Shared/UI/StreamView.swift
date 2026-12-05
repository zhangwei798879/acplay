import AVFoundation
import GameController
import SwiftUI

struct StreamView: View {
    let target: StreamTarget
    var onFinish: (String) -> Void

    @StateObject private var session: StreamSession
    @State private var prefs: HostPreferences
    @State private var fillMode = PreferencesStore.shared.fillMode
    @State private var latencyEcho = PreferencesStore.shared.latencyEcho
    @State private var keyboard = false
    /// 第一次出画面的时间，评分计数用（断线重连不重置）
    @State private var streamingSince: Date?

    init(target: StreamTarget, height: Int, fps: Int, viaTunnel: Bool = false, onFinish: @escaping (String) -> Void) {
        self.target = target
        self.onFinish = onFinish
        _session = StateObject(wrappedValue: StreamSession(target: target, height: height, fps: fps, viaTunnel: viaTunnel))
        _prefs = State(initialValue: PreferencesStore.shared.preferences(for: target.id))
    }

    /// 串流电脑时 iPad 默认直接点、iPhone 默认触控板，菜单里可以改
    static func directTouch(_ prefs: HostPreferences) -> Bool {
        #if os(iOS)
        prefs.usesDirectTouch(isPad: UIDevice.current.userInterfaceIdiom == .pad)
        #else
        false
        #endif
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            StreamLayerView(session: session, menuOpen: session.menuOpen, directTouch: Self.directTouch(prefs), keyboard: $keyboard)
                .ignoresSafeArea()
            #if os(tvOS)
            // 菜单关着时焦点停在这块透明层上，遥控器返回键才会走到串流页的 onBackCommand；
            // 菜单打开时去掉它，焦点进菜单
            if !session.menuOpen {
                Color.clear.focusable().ignoresSafeArea()
            }
            #endif
            if prefs.showOverlay {
                StatusBar(overlay: session.overlay)
                    .padding(40)
            }
            if latencyEcho, session.inputActive {
                // 延迟测试：本机立刻画出，拍视频时从白块亮起数到游戏画面变化
                Rectangle().fill(.white)
                    .frame(width: 140, height: 140)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(40)
            }
            #if !os(tvOS)
            // 触屏和鼠标用户没有手柄组合键也能打开菜单
            if !session.menuOpen {
                HStack(spacing: 12) {
                    Button("菜单") { keyboard = false; session.menuOpen = true }
                    #if os(iOS)
                    // 串流电脑时打字用；外接键盘不需要点它
                    if session.target.isPC {
                        Button(keyboard ? String(localized: "收起键盘") : String(localized: "键盘")) { keyboard.toggle() }
                    }
                    #endif
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .glassPanel(Capsule())
                .opacity(0.7)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            #endif
            if session.phase == .streaming, session.overlay.controller == String(localized: "未连接"), !session.menuOpen,
               !session.target.pointerOnly {
                centered("没有检测到手柄：请在系统设置的蓝牙里连接手柄")
            }
            if let notice = session.notice {
                Text(notice)
                    .padding(.horizontal, 22).padding(.vertical, 14)
                    .glassPanel(Capsule())
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 60)
            }
            switch session.phase {
            case .connecting:
                centered("正在连接…", busy: true)
            case .reconnecting(let attempt):
                centered("连接断开，正在重连（\(attempt)/\(StreamSession.maxReconnects)）…", busy: true)
            case .waitingForRelease:
                centered("正在等主机释放上一次连接…", busy: true)
            default:
                EmptyView()
            }
            if session.menuOpen {
                #if os(iOS)
                // 点菜单外面任意处关闭菜单（iPhone/iPad 没有返回键）
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { session.menuOpen = false }
                #endif
                StreamMenu(session: session, prefs: $prefs, fillMode: $fillMode, latencyEcho: $latencyEcho) { sleep in
                    session.stop(message: String(localized: "已退出"), sleepHost: sleep)
                }
            }
        }
        .background(.black)
        .hideSystemChrome()
        // 遥控器返回键 / Mac 的 Esc：先打开串流菜单，不直接退出（退出在菜单里选）。
        // 之前返回键会被系统拿去直接关掉全屏页，用户一按就掉线
        .onBackCommand {
            if !session.menuOpen { session.menuOpen = true }
        }
        .onAppear {
            #if DEBUG
            debugTrace("StreamView appeared")
            #endif
            applyFillMode()
            #if DEBUG
            // 在家没有能串流的主机时看菜单布局：-AnyPlayMenuPreview YES 不连主机，直接打开菜单
            if UserDefaults.standard.bool(forKey: "AnyPlayMenuPreview") {
                session.menuOpen = true
                return
            }
            #endif
            session.start()
        }
        .onDisappear {
            #if DEBUG
            debugTrace("StreamView disappeared")
            #endif
            session.stop()
        }
        .onChange(of: fillMode) { _, mode in
            PreferencesStore.shared.fillMode = mode
            applyFillMode()
        }
        .onChange(of: prefs) { _, new in PreferencesStore.shared.set(new, for: target.id) }
        .onChange(of: latencyEcho) { _, on in PreferencesStore.shared.latencyEcho = on }
        .onReceive(session.$phase) { phase in
            if case .streaming = phase, streamingSince == nil { streamingSince = Date() }
            if case .ended(let message, let isError) = phase {
                if ReviewPrompt.recordEnd(streamedFor: streamingSince.map { Date().timeIntervalSince($0) }, isError: isError) {
                    ReviewPrompt.pending = true
                }
                onFinish(message)
            }
        }
    }

    /// 画面中央的提示；连接中时带 Logo 和转圈
    private func centered(_ text: LocalizedStringKey, busy: Bool = false) -> some View {
        VStack(spacing: 20) {
            if busy {
                LogoMark(size: 72)
                ProgressView()
            }
            Text(text).font(.title2).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 32).padding(.vertical, 24)
        .glassPanel(cornerRadius: 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func applyFillMode() {
        session.displayLayer.videoGravity = switch fillMode {
        case .fit: .resizeAspect
        case .fill: .resizeAspectFill
        case .stretch: .resize
        }
    }
}

/// 串流中菜单：长按 PS 键（tvOS 为 Share+Options）1 秒，或按遥控器菜单键呼出
private struct StreamMenu: View {
    @ObservedObject var session: StreamSession
    @Binding var prefs: HostPreferences
    @Binding var fillMode: FillMode
    @Binding var latencyEcho: Bool
    var onExit: (_ sleepHost: Bool) -> Void

    @State private var height = 1080
    @State private var fps = 60
    @State private var editingMapping = false
    @State private var givingFeedback = false
    @FocusState private var resumeFocused: Bool
    /// Mac / iPhone / iPad：系统不让手柄操作界面，菜单自己读手柄（十字键选、✕ 确认、○ 关闭）。tvOS 用系统焦点
    @State private var padFocus: PadItem?
    @StateObject private var pad = MenuPadReader()

    var body: some View {
        Group {
            if editingMapping || givingFeedback {
                Group {
                    if editingMapping {
                        MappingEditor(session: session) { editingMapping = false }
                    } else {
                        FeedbackView(context: feedbackContext) { givingFeedback = false }
                    }
                }
                .padding(48)
                .frame(width: 760)
                .glassPanel(cornerRadius: 32)
                .shadow(color: .black.opacity(0.5), radius: 40, y: 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 满屏半透明、左右两栏，一页看全不用上下滑（用户要求）；
                // 实在放不下（小屏 iPhone 横屏）才退回可滚动
                // 菜单放在玻璃面板里：只靠半透明底色时，背后游戏画面的文字会和菜单文字叠在一起（Mac 实测）
                ViewThatFits(in: .vertical) {
                    menu
                    ScrollView(.vertical) { menu }
                }
                .padding(Self.panelPadding)
                .glassPanel(cornerRadius: 32)
                .padding(.horizontal, .pagePadding)
                .padding(.vertical, Self.menuVerticalPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.6).ignoresSafeArea())
                #if os(macOS)
                .controlSize(.large)
                .font(.title3)
                #endif
            }
        }
        #if !os(tvOS)
        .onAppear {
            // 连着手柄就直接高亮"继续游戏"，按 ✕ 即回到游戏
            if GCController.controllers().contains(where: { $0.extendedGamepad != nil }) { padFocus = .resume }
            pad.start { handlePad($0) }
        }
        .onDisappear { pad.stop() }
        #endif
        .onAppear {
            height = session.height
            fps = session.fps
            // 串流页在 tvOS 上是盖在首页上的一层，焦点不会自动进菜单，手动放到"继续游戏"
            DispatchQueue.main.async { resumeFocused = true }
        }
        .onBackCommand {
            if editingMapping || givingFeedback {
                editingMapping = false
                givingFeedback = false
            } else {
                session.menuOpen = false
            }
        }
    }

    private static var menuVerticalPadding: CGFloat {
        #if os(iOS)
        16
        #else
        40
        #endif
    }

    private static var panelPadding: CGFloat {
        #if os(iOS)
        14
        #else
        40
        #endif
    }

    private static var rowSpacing: CGFloat {
        #if os(tvOS)
        22
        #elseif os(iOS)
        6     // iPhone 横屏只有约 390 点高，14 时最后一行"延迟测试"被切掉（实测）
        #else
        14
        #endif
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing + 8) {
            HStack(spacing: 14) {
                #if os(iOS)
                LogoMark(size: 28)
                Text("串流菜单").font(.title3).bold()
                #else
                LogoMark(size: 40)
                Text("串流菜单").font(.title).bold()
                #endif
            }
            HStack(alignment: .top, spacing: 56) {
                // 左栏：动作
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    Button(session.target.isPC ? String(localized: "返回电脑画面") : String(localized: "继续游戏")) { session.menuOpen = false }
                        .buttonStyle(.borderedProminent)
                        .focused($resumeFocused)
                        .padHighlight(padFocus == .resume)
                    Button(session.mapping.isDefault ? String(localized: "按键映射…") : String(localized: "按键映射…（已修改）")) { editingMapping = true }
                        .padHighlight(padFocus == .mapping)
                    Button("反馈") { givingFeedback = true }
                        .padHighlight(padFocus == .feedback)
                    Button("退出串流", role: .destructive) { onExit(prefs.sleepOnExit) }
                        .padHighlight(padFocus == .exit)
                }
                .fixedSize()
                // 右栏：设置
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    Picker("画质", selection: $height) {
                        Text("720p").tag(720)
                        Text("1080p").tag(1080)
                    }
                    .labeled("画质")
                    .padHighlight(padFocus == .quality)
                    Picker("帧率", selection: $fps) {
                        Text("30").tag(30)
                        Text("60").tag(60)
                    }
                    .labeled("帧率")
                    .padHighlight(padFocus == .fps)
                    if qualityChanged {
                        Button("应用画质（会重新连接）") { applyQuality() }
                            .padHighlight(padFocus == .apply)
                    }
                    Picker("画面", selection: $fillMode) {
                        ForEach(FillMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labeled("画面")
                    .padHighlight(padFocus == .fill)
                    #if os(iOS)
                    if session.target.isPC {
                        Picker("触控", selection: Binding(get: { StreamView.directTouch(prefs) }, set: { prefs.directTouch = $0 })) {
                            Text("直接点").tag(true)
                            Text("触控板").tag(false)
                        }
                        .labeled("触控")
                        .padHighlight(padFocus == .touch)
                    }
                    #endif
                    Toggle("显示状态条", isOn: $prefs.showOverlay)
                        .padHighlight(padFocus == .overlay)
                    Toggle("退出时让主机休眠", isOn: $prefs.sleepOnExit)
                        .padHighlight(padFocus == .sleep)
                    Toggle("延迟测试（按键时左下角亮白块）", isOn: $latencyEcho)
                        .padHighlight(padFocus == .latency)
                }
                .frame(maxWidth: 820, alignment: .leading)
            }
        }
        .pickerStyle(.segmented)
        #if os(iOS)
        .controlSize(.small)
        #endif
        .frame(maxWidth: 1400, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 手柄在菜单里能停的位置：左栏动作、右栏设置
enum PadItem {
    case resume, mapping, feedback, exit
    case quality, fps, apply, fill, touch, overlay, sleep, latency
}

private extension StreamMenu {
    var qualityChanged: Bool { height != session.height || fps != session.fps }

    func applyQuality() {
        prefs.height = height
        prefs.fps = fps
        session.restart(height: height, fps: fps)
    }

    var leftColumn: [PadItem] { [.resume, .mapping, .feedback, .exit] }

    var rightColumn: [PadItem] {
        var items: [PadItem] = [.quality, .fps]
        if qualityChanged { items.append(.apply) }
        items.append(.fill)
        #if os(iOS)
        if session.target.isPC { items.append(.touch) }
        #endif
        items += [.overlay, .sleep, .latency]
        return items
    }

    func handlePad(_ input: MenuPadReader.Input) {
        // 映射编辑、反馈页打开时不抢输入；○ 先关子页
        if editingMapping || givingFeedback {
            if input == .back { editingMapping = false; givingFeedback = false }
            return
        }
        guard let current = padFocus else {
            // 第一次按键只把高亮放到"继续游戏"，不直接执行
            if input != .back { padFocus = .resume } else { session.menuOpen = false }
            return
        }
        let left = leftColumn, right = rightColumn
        let inLeft = left.contains(current)
        let column = inLeft ? left : right
        let row = column.firstIndex(of: current) ?? 0
        switch input {
        case .up: padFocus = column[max(0, row - 1)]
        case .down: padFocus = column[min(column.count - 1, row + 1)]
        case .left: if !inLeft { padFocus = left[min(row, left.count - 1)] }
        case .right: if inLeft { padFocus = right[min(row, right.count - 1)] }
        case .back: session.menuOpen = false
        case .confirm: activate(current)
        }
    }

    func activate(_ item: PadItem) {
        switch item {
        case .resume: session.menuOpen = false
        case .mapping: editingMapping = true
        case .feedback: givingFeedback = true
        case .exit: onExit(prefs.sleepOnExit)
        case .quality: height = height == 1080 ? 720 : 1080
        case .fps: fps = fps == 60 ? 30 : 60
        case .apply: applyQuality(); padFocus = .resume
        case .fill:
            let all = FillMode.allCases
            fillMode = all[((all.firstIndex(of: fillMode) ?? 0) + 1) % all.count]
        case .touch:
            #if os(iOS)
            prefs.directTouch = !StreamView.directTouch(prefs)
            #endif
        case .overlay: prefs.showOverlay.toggle()
        case .sleep: prefs.sleepOnExit.toggle()
        case .latency: latencyEcho.toggle()
        }
        // "应用画质"按钮消失后，高亮不能停在不存在的项上
        if padFocus == .apply && !qualityChanged { padFocus = .fps }
    }
    var feedbackContext: String {
        // 反馈内容给开发者看，不翻译
        var text = "串流中 \(session.height)p\(session.fps)，状态条 \(session.overlay.resolution) \(session.overlay.fps) fps 丢包 \(String(format: "%.2f", session.overlay.packetLossPercent))%"
        if let game = session.game { text += "，游戏 \(game.titleID) \(game.name)" }
        return text
    }
}

/// 状态条：延迟、帧率、码率、丢包；开发版下方另有手柄和震动的调试信息
private struct StatusBar: View {
    let overlay: StreamSession.Overlay
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text("\(overlay.resolution)  \(overlay.fps) fps  延迟 \(Int(overlay.rttMs.rounded())) ms")
            Text(String(format: String(localized: "%.1f Mbps  丢包 %.2f%%"), overlay.bitrateMbps, overlay.packetLossPercent))
            Text(String(format: String(localized: "解码 %.1f ms  丢帧 %d"), overlay.decodeMs, overlay.framesLost))
            #if DEBUG
            // 调试信息只在开发版显示（上架清单第 6 项）
            Text("手柄：\(overlay.controller)")
            Text("震动事件：\(overlay.rumble)")
            #endif
        }
        .font(.system(size: 22, design: .monospaced))
        .padding(12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(.white)
    }
}

/// 视频层放在 GCEventViewController 里：串流时手柄输入不再驱动界面（不会误触返回）
#if os(macOS)
private struct StreamLayerView: NSViewControllerRepresentable {
    let session: StreamSession
    let menuOpen: Bool
    let directTouch: Bool
    @Binding var keyboard: Bool   // Mac 有实体键盘，不用屏幕键盘

    func makeNSViewController(context: Context) -> StreamViewController {
        StreamViewController(layer: session.displayLayer, pointerInput: session.target.isPC)
    }

    func updateNSViewController(_ controller: StreamViewController, context: Context) {
        controller.controllerUserInteractionEnabled = menuOpen
        controller.pointerEnabled = !menuOpen
    }
}
#else
private struct StreamLayerView: UIViewControllerRepresentable {
    let session: StreamSession
    let menuOpen: Bool
    let directTouch: Bool
    @Binding var keyboard: Bool

    func makeUIViewController(context: Context) -> StreamViewController {
        let controller = StreamViewController(layer: session.displayLayer, pointerInput: session.target.isPC)
        #if os(iOS)
        // 用户用系统键盘自己的收起键关掉时，按钮文字跟着变回"键盘"
        let keyboard = $keyboard
        controller.onKeyboardHidden = { keyboard.wrappedValue = false }
        #endif
        return controller
    }

    /// 菜单打开时让手柄重新驱动界面（焦点移动、确认），关上后再交给游戏
    func updateUIViewController(_ controller: StreamViewController, context: Context) {
        controller.controllerUserInteractionEnabled = menuOpen
        controller.pointerEnabled = !menuOpen
        #if os(iOS)
        controller.directTouch = directTouch
        controller.setKeyboard(visible: keyboard && !menuOpen)
        #endif
    }
}
#endif

final class StreamViewController: GCEventViewController {
    private let videoLayer: AVSampleBufferDisplayLayer
    /// 串流电脑时转发键鼠 / 触控板手势；PlayStation 串流为 false
    private let pointerInput: Bool
    /// 菜单打开时不转发
    var pointerEnabled = false
    /// iOS 串流电脑：true = 直接点（手指位置就是鼠标位置），false = 触控板（手指挪指针）
    var directTouch = false
    /// 画面宽高比（我们请求的串流都是 16:9），鼠标绝对位置按它换算
    private let videoSize = CGSize(width: 16, height: 9)

    init(layer: AVSampleBufferDisplayLayer, pointerInput: Bool) {
        videoLayer = layer
        self.pointerInput = pointerInput
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var contentRect: CGRect {
        PCVideoRect.content(bounds: view.bounds, video: videoSize, gravity: videoLayer.videoGravity)
    }

    #if os(macOS)
    private var monitors: [Any] = []
    private var heldModifiers: UInt8 = 0

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = .black
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.layer?.addSublayer(videoLayer)
        controllerUserInteractionEnabled = false
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        videoLayer.frame = view.bounds
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard pointerInput, monitors.isEmpty else { return }
        view.window?.acceptsMouseMovedEvents = true
        let keys: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: keys) { [weak self] event in
            guard let self, self.pointerEnabled, event.window === self.view.window else { return event }
            return self.handleKey(event) ? nil : event
        } as Any)
        let mouse: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                            .otherMouseDown, .otherMouseUp, .scrollWheel]
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: mouse) { [weak self] event in
            // 鼠标事件照常交给界面（"菜单"按钮要能点），同时转发给电脑
            if let self, self.pointerEnabled, event.window === self.view.window { self.handleMouse(event) }
            return event
        } as Any)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        releaseModifiers()
    }

    /// 返回 true 表示已转发、不再交给本机。带 Command 的组合键留给 macOS（⌘Q、⌘Tab 等）
    private func handleKey(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            guard let modifier = PCKeyMap.modifierKeys[event.keyCode] else { return false }
            let down = isDown(modifier: event.keyCode, flags: event.modifierFlags)
            heldModifiers = down ? heldModifiers | modifier.flag : heldModifiers & ~modifier.flag
            PCPointer.key(modifier.vk, down: down, modifiers: heldModifiers)
            return true
        }
        if event.modifierFlags.contains(.command) { return false }
        guard let vk = PCKeyMap.windowsKey(macKeyCode: event.keyCode) else { return false }
        if event.type == .keyDown, event.isARepeat { return true }   // 按住不放由电脑自己重复
        PCPointer.key(vk, down: event.type == .keyDown, modifiers: heldModifiers)
        return true
    }

    private func isDown(modifier keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        switch keyCode {
        case 0x38, 0x3C: flags.contains(.shift)
        case 0x3B, 0x3E: flags.contains(.control)
        default: flags.contains(.option)
        }
    }

    /// 离开串流时松开所有修饰键，免得电脑上 Shift / Ctrl 卡住
    private func releaseModifiers() {
        guard heldModifiers != 0 else { return }
        for (_, modifier) in PCKeyMap.modifierKeys where heldModifiers & modifier.flag != 0 {
            PCPointer.key(modifier.vk, down: false, modifiers: 0)
        }
        heldModifiers = 0
    }

    private func handleMouse(_ event: NSEvent) {
        let local = view.convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: local.x, y: view.bounds.height - local.y)   // NSView 原点在左下
        switch event.type {
        case .scrollWheel:
            let precise = event.hasPreciseScrollingDeltas
            PCPointer.scroll(vertical: PCScroll.amount(delta: event.scrollingDeltaY, precise: precise),
                             horizontal: -PCScroll.amount(delta: event.scrollingDeltaX, precise: precise))
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            guard view.bounds.contains(local) else { return }
            PCPointer.position(point, in: contentRect)
            let button: Int32 = switch event.type {
            case .leftMouseDown, .leftMouseUp: Int32(ML_MOUSE_LEFT)
            case .rightMouseDown, .rightMouseUp: Int32(ML_MOUSE_RIGHT)
            default: Int32(ML_MOUSE_MIDDLE)
            }
            PCPointer.button(button, down: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type))
        default:
            guard view.bounds.contains(local) else { return }
            PCPointer.position(point, in: contentRect)
        }
    }
    #else
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.layer.addSublayer(videoLayer)
        controllerUserInteractionEnabled = false
        #if os(iOS)
        if pointerInput { addTouchpadGestures() }
        #endif
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        videoLayer.frame = view.bounds
    }
    #endif

    #if os(iOS)
    // 两种触控方式（菜单里切换，iPad 默认直接点、iPhone 默认触控板）：
    // 触控板：单指拖动移动鼠标、单击左键、双指单击右键、双指拖动滚动、长按后拖动为按住左键拖拽；
    // 直接点：手指点哪里就点哪里，单指拖动 = 按住左键拖，长按 = 右键，双指单击右键、双指拖动滚动。
    // iPad 外接鼠标 / 触控板另走指针手势：位置一一对应
    private func addTouchpadGestures() {
        let finger = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let pointer = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]

        let move = UIPanGestureRecognizer(target: self, action: #selector(movePointer(_:)))
        move.maximumNumberOfTouches = 1
        move.allowedTouchTypes = finger
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrollPointer(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.allowedTouchTypes = finger
        let leftClick = UITapGestureRecognizer(target: self, action: #selector(leftClick(_:)))
        leftClick.allowedTouchTypes = finger
        let rightClick = UITapGestureRecognizer(target: self, action: #selector(rightClick(_:)))
        rightClick.numberOfTouchesRequired = 2
        rightClick.allowedTouchTypes = finger
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragPointer(_:)))
        drag.minimumPressDuration = 0.35
        drag.allowedTouchTypes = finger

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hoverPointer(_:)))
        let pointerDrag = UIPanGestureRecognizer(target: self, action: #selector(pointerDrag(_:)))
        pointerDrag.allowedTouchTypes = pointer
        let pointerClick = UITapGestureRecognizer(target: self, action: #selector(pointerClick(_:)))
        pointerClick.allowedTouchTypes = pointer
        let pointerRightClick = UITapGestureRecognizer(target: self, action: #selector(pointerRightClick(_:)))
        pointerRightClick.buttonMaskRequired = .secondary
        pointerRightClick.allowedTouchTypes = pointer
        // 鼠标滚轮 / 触控板双指滚动：没有触点，只有滚动量
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrollPointer(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.maximumNumberOfTouches = 0

        [move, scroll, leftClick, rightClick, drag, hover, pointerDrag, pointerClick, pointerRightClick, wheel]
            .forEach(view.addGestureRecognizer)

        keyboardField.onText = { [weak self] text in if self?.pointerEnabled == true { PCPointer.type(text) } }
        keyboardField.onBackspace = { [weak self] in if self?.pointerEnabled == true { PCPointer.tap(0x08) } }
        view.addSubview(keyboardField)
    }

    // MARK: 屏幕键盘（"键盘"按钮）

    private let keyboardField = KeyboardField(frame: CGRect(x: 0, y: 0, width: 1, height: 1))

    func setKeyboard(visible: Bool) {
        guard pointerInput, visible != keyboardField.isFirstResponder else { return }
        if visible { keyboardField.becomeFirstResponder() } else { keyboardField.resignFirstResponder(); becomeFirstResponder() }
    }

    var onKeyboardHidden: (() -> Void)? {
        get { keyboardField.onHide }
        set { keyboardField.onHide = newValue }
    }

    // MARK: 外接键盘（iPad / 蓝牙键盘）：按物理按键转发，组合键、方向键、F 键都能用

    override var canBecomeFirstResponder: Bool { pointerInput }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if pointerInput { becomeFirstResponder() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        releaseHardwareModifiers()
    }

    private var heldModifiers: UInt8 = 0

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        #if DEBUG
        debugTrace("ui press began types=\(presses.map { $0.type.rawValue }) uiEnabled=\(controllerUserInteractionEnabled)")
        #endif
        if !forward(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    private func forward(_ presses: Set<UIPress>, down: Bool) -> Bool {
        guard pointerInput, pointerEnabled else { return false }
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let usage = key.keyCode.rawValue
            if let modifier = PCKeyMap.hidModifiers[usage] {
                heldModifiers = down ? heldModifiers | modifier.flag : heldModifiers & ~modifier.flag
                PCPointer.key(modifier.vk, down: down, modifiers: heldModifiers)
                handled = true
            } else if let vk = PCKeyMap.windowsKey(hidUsage: usage) {
                PCPointer.key(vk, down: down, modifiers: heldModifiers)
                handled = true
            }
        }
        return handled
    }

    private func releaseHardwareModifiers() {
        guard heldModifiers != 0 else { return }
        for (_, modifier) in PCKeyMap.hidModifiers where heldModifiers & modifier.flag != 0 {
            PCPointer.key(modifier.vk, down: false, modifiers: 0)
        }
        heldModifiers = 0
    }

    // MARK: iPad 外接鼠标 / 触控板

    @objc private func hoverPointer(_ hover: UIHoverGestureRecognizer) {
        guard pointerEnabled else { return }
        PCPointer.position(hover.location(in: view), in: contentRect)
    }

    @objc private func pointerDrag(_ pan: UIPanGestureRecognizer) {
        guard pointerEnabled else { return }
        PCPointer.position(pan.location(in: view), in: contentRect)
        switch pan.state {
        case .began: PCPointer.button(Int32(ML_MOUSE_LEFT), down: true)
        case .ended, .cancelled, .failed: PCPointer.button(Int32(ML_MOUSE_LEFT), down: false)
        default: break
        }
    }

    @objc private func pointerClick(_ tap: UITapGestureRecognizer) {
        guard pointerEnabled else { return }
        PCPointer.position(tap.location(in: view), in: contentRect)
        PCPointer.click(Int32(ML_MOUSE_LEFT))
    }

    @objc private func pointerRightClick(_ tap: UITapGestureRecognizer) {
        guard pointerEnabled else { return }
        PCPointer.position(tap.location(in: view), in: contentRect)
        PCPointer.click(Int32(ML_MOUSE_RIGHT))
    }

    @objc private func movePointer(_ pan: UIPanGestureRecognizer) {
        guard pointerEnabled, lastDragPoint == nil else { return }
        if directTouch {
            // 直接点：手指按下的位置就是鼠标位置，拖动 = 按住左键拖（拖窗口、选文字、拖滚动条）
            PCPointer.position(pan.location(in: view), in: contentRect)
            switch pan.state {
            case .began: PCPointer.button(Int32(ML_MOUSE_LEFT), down: true)
            case .ended, .cancelled, .failed: PCPointer.button(Int32(ML_MOUSE_LEFT), down: false)
            default: break
            }
            return
        }
        let t = pan.translation(in: view)
        PCPointer.move(dx: t.x * 1.5, dy: t.y * 1.5)
        pan.setTranslation(.zero, in: view)
    }

    @objc private func scrollPointer(_ pan: UIPanGestureRecognizer) {
        guard pointerEnabled else { return }
        let t = pan.translation(in: view)
        // 和 iOS 自己的滚动方向一致：手指往下拖，内容往下走（Windows 里是向上滚）
        PCPointer.scroll(vertical: PCScroll.amount(delta: t.y, precise: true),
                         horizontal: -PCScroll.amount(delta: t.x, precise: true))
        pan.setTranslation(.zero, in: view)
    }

    @objc private func leftClick(_ tap: UITapGestureRecognizer) {
        guard pointerEnabled else { return }
        if directTouch { PCPointer.position(tap.location(in: view), in: contentRect) }
        PCPointer.click(Int32(ML_MOUSE_LEFT))
    }

    @objc private func rightClick(_ tap: UITapGestureRecognizer) {
        guard pointerEnabled else { return }
        if directTouch { PCPointer.position(tap.location(in: view), in: contentRect) }
        PCPointer.click(Int32(ML_MOUSE_RIGHT))
    }

    private var lastDragPoint: CGPoint?

    @objc private func dragPointer(_ press: UILongPressGestureRecognizer) {
        guard pointerEnabled else { return }
        let point = press.location(in: view)
        if directTouch {
            // 直接点模式下拖动已经由单指拖动负责；按住不动 = 在手指处右键（和 iPad 上长按出菜单的习惯一致）
            if press.state == .began {
                PCPointer.position(point, in: contentRect)
                PCPointer.click(Int32(ML_MOUSE_RIGHT))
            }
            return
        }
        switch press.state {
        case .began:
            lastDragPoint = point
            PCPointer.button(Int32(ML_MOUSE_LEFT), down: true)
        case .changed:
            if let last = lastDragPoint { PCPointer.move(dx: (point.x - last.x) * 1.5, dy: (point.y - last.y) * 1.5) }
            lastDragPoint = point
        default:
            lastDragPoint = nil
            PCPointer.button(Int32(ML_MOUSE_LEFT), down: false)
        }
    }
    #endif
}

#if os(iOS)
/// 看不见的输入框：弹出系统键盘，拼音等输入法选好字（没有未确认的拼音）后整段发给电脑，再清空。
/// 框里空着时按退格，就给电脑发一次退格键
final class KeyboardField: UITextField, UITextFieldDelegate {
    var onText: ((String) -> Void)?
    var onBackspace: (() -> Void)?
    var onHide: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        alpha = 0.01
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        returnKeyType = .default
        delegate = self
        addTarget(self, action: #selector(changed), for: .editingChanged)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        guard markedTextRange == nil, let text, !text.isEmpty else { return }
        onText?(text)
        self.text = ""
    }

    override func deleteBackward() {
        if (text ?? "").isEmpty { onBackspace?() } else { super.deleteBackward() }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onText?("\n")
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        onHide?()
    }
}
#endif

