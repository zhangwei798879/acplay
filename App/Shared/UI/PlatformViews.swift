import GameController
import SwiftUI

/// 只在有软键盘的平台生效的修饰符
extension View {
    func numericKeyboard(allowPunctuation: Bool = false) -> some View {
        #if os(macOS)
        self
        #elseif os(iOS)
        // iPad 上 sheet 里的 .numberPad 会让系统键盘崩溃（配对页一点 PIN 输入框就闪退，
        // https://developer.apple.com/forums/thread/820692），iPad 改用数字符号键盘
        keyboardType(allowPunctuation || UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .numberPad)
        #else
        keyboardType(allowPunctuation ? .numbersAndPunctuation : .numberPad)
        #endif
    }
}

extension CGFloat {
    /// 页面上下留白：电视系统已经留了安全边距，再加 80 首页两排卡片就放不下一屏（用户要求不滚动）
    static var pageVerticalPadding: CGFloat {
        #if os(tvOS)
        16
        #else
        pagePadding
        #endif
    }

    /// 首页卡片：内边距、行距、卡片行上下给焦点放大留的空间。电视上收紧，一屏放下主机和电脑两排
    static var cardPadding: CGFloat {
        #if os(tvOS)
        22
        #else
        26
        #endif
    }

    static var cardSpacing: CGFloat {
        #if os(tvOS)
        8
        #else
        12
        #endif
    }

    static var cardRowPadding: CGFloat {
        #if os(tvOS)
        24
        #else
        30
        #endif
    }

    /// 页面四周留白：电视远距离观看留得多，手机留得少
    static var pagePadding: CGFloat {
        #if os(tvOS)
        80
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? 24 : 48
        #else
        40
        #endif
    }
}

extension View {
    /// 串流画面：iOS/tvOS 全屏覆盖；macOS 铺满当前窗口（可用窗口的全屏按钮放大）
    @ViewBuilder
    func streamCover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(macOS)
        overlay {
            if isPresented.wrappedValue {
                content().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #elseif os(tvOS)
        // tvOS 不用 fullScreenCover：遥控器返回键会被系统直接拿去关掉全屏页（拦不住），串流一按就断。
        // 改成盖在首页上的一层，返回键由串流页自己处理（打开菜单）；首页在下面停用，焦点不会跑过去
        disabled(isPresented.wrappedValue)
            .overlay {
                if isPresented.wrappedValue {
                    content()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                }
            }
        #else
        fullScreenCover(isPresented: isPresented, content: content)
        #endif
    }

    /// 串流时隐藏 iPhone/iPad 的状态栏和底部横条
    @ViewBuilder
    func hideSystemChrome() -> some View {
        #if os(iOS)
        statusBarHidden().persistentSystemOverlays(.hidden)
        #else
        self
        #endif
    }
}

extension Font {
    /// 卡片左上角图标：电视上小一号，省高度
    static var cardIcon: Font {
        #if os(tvOS)
        .title3
        #else
        .title2
        #endif
    }
}

extension View {
    /// 首页主机卡片：所有平台统一用玻璃卡片（Theme.swift），tvOS 另带系统的视差高光
    func hostCardButtonStyle() -> some View {
        buttonStyle(GlassCardButtonStyle())
    }
}

extension View {
    /// tvOS 遥控器菜单键、Mac 的 Esc；iOS 没有对应按键，靠界面上的按钮
    @ViewBuilder
    func onBackCommand(_ action: @escaping () -> Void) -> some View {
        #if os(iOS)
        self
        #else
        onExitCommand(perform: action)
        #endif
    }
}

extension View {
    /// tvOS/macOS 的焦点分区：让焦点能从卡片行"向上"跳到右上角的按钮（不在正上方也行）
    @ViewBuilder
    func focusGroup() -> some View {
        #if os(iOS)
        self
        #else
        focusSection()
        #endif
    }
}

extension View {
    /// 弹出页的布局：iPhone 横屏高度只有约 430pt，内容放进滚动视图、输入框加边框；
    /// 电视和电脑保持固定的最小尺寸
    @ViewBuilder
    func sheetLayout(minWidth: CGFloat, minHeight: CGFloat = 0) -> some View {
        #if os(iOS)
        // 内容和底色都撑满整屏：不撑时 iPhone 横屏整屏弹出页只在中间一窄条（实测）
        ScrollView(.vertical) { frame(maxWidth: .infinity, alignment: .topLeading) }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { AuroraBackground(animated: false).ignoresSafeArea() }
        #elseif os(tvOS)
        // 电视上弹出页铺满整屏，底色和首页同一个色调
        frame(minWidth: minWidth, minHeight: minHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { AuroraBackground(animated: false) }
        #else
        frame(minWidth: minWidth, minHeight: minHeight)
            .background { AuroraBackground(animated: false) }
        #endif
    }
}

extension View {
    /// 分段选择器在 iPhone 上不显示自己的名称，统一在左边放一个文字标签
    /// 标题按本地化键查翻译（11-28 修：原来是 String，英文界面仍显示"分辨率""帧率"）
    func labeled(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 16) {
            Text(title)
            labelsHidden()
        }
    }
}


/// 串流菜单里读手柄：Mac / iPhone / iPad 系统不让手柄操作界面，菜单打开时自己轮询（30 次/秒，按下沿触发）。
/// 打开菜单那一刻还按着的键（Share+Options 组合）不算，松开后再按才算
@MainActor
final class MenuPadReader: ObservableObject {
    enum Input { case up, down, left, right, confirm, back }

    private var timer: Timer?
    private var last: Set<Input> = []
    private var armed = false

    func start(_ handler: @escaping (Input) -> Void) {
        stop()
        last = current()
        armed = false
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = self.current()
                if !self.armed { if now.isEmpty { self.armed = true }; self.last = now; return }
                for input in now.subtracting(self.last) { handler(input) }
                self.last = now
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func current() -> Set<Input> {
        guard let pad = GCController.controllers().first(where: { $0.extendedGamepad != nil })?.extendedGamepad else { return [] }
        var set: Set<Input> = []
        let x = pad.dpad.xAxis.value + pad.leftThumbstick.xAxis.value
        let y = pad.dpad.yAxis.value + pad.leftThumbstick.yAxis.value
        if y > 0.5 { set.insert(.up) }
        if y < -0.5 { set.insert(.down) }
        if x < -0.5 { set.insert(.left) }
        if x > 0.5 { set.insert(.right) }
        if pad.buttonA.isPressed { set.insert(.confirm) }
        if pad.buttonB.isPressed { set.insert(.back) }
        return set
    }
}

extension View {
    /// 手柄选中的菜单项：外圈描一道强调色（tvOS 有系统焦点，不用）
    @ViewBuilder
    func padHighlight(_ on: Bool) -> some View {
        #if os(tvOS)
        self
        #else
        padding(4)
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Theme.accent, lineWidth: on ? 3 : 0)
            }
        #endif
    }
}

extension View {
    /// 弹出页：iPhone 上整屏（系统 sheet 横屏时只占中间一窄条，两边发灰，用户实测"显示不全"）；
    /// iPad / Mac / 电视照旧用 sheet
    @ViewBuilder
    func pageSheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            fullScreenCover(isPresented: isPresented, content: content)
        } else {
            sheet(isPresented: isPresented, content: content)
        }
        #else
        sheet(isPresented: isPresented, content: content)
        #endif
    }

    @ViewBuilder
    func pageSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            fullScreenCover(item: item, content: content)
        } else {
            sheet(item: item, content: content)
        }
        #else
        sheet(item: item, content: content)
        #endif
    }
}


/// iPhone 横屏（高度很矮）时首页用紧凑排版：不显示大标题和卡片图标，卡片变矮变窄，一屏放下两排
private struct CompactPageKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var compactPage: Bool {
        get { self[CompactPageKey.self] }
        set { self[CompactPageKey.self] = newValue }
    }
}
