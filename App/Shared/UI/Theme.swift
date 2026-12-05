import SwiftUI

/// 界面风格"暗色流光"（11-11 用户选定，效果图见 Design/mockup/ui-logo-mockup.html）：
/// 深色底 + 缓慢流动的紫蓝光斑，主机卡是半透明玻璃，Logo 是"C 环 + 播放键"。
enum Theme {
    static let purple = Color(red: 0.478, green: 0.294, blue: 1.0)    // #7A4BFF
    static let blue = Color(red: 0.227, green: 0.357, blue: 1.0)      // #3A5BFF
    static let cyan = Color(red: 0.094, green: 0.714, blue: 0.910)    // #18B6E8
    static let base = Color(red: 0.027, green: 0.027, blue: 0.051)   // #07070D
    /// 按钮、开关、高亮的强调色；系统控件用资源里同值的 AccentColor（Tools/icons/make-icons.py）
    static let accent = Color(red: 0.420, green: 0.482, blue: 1.0)   // #6B7BFF

    static let brandGradient = LinearGradient(colors: [purple, blue, cyan],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: - 背景

/// 首页背景：三团柔光各自以 20–30 秒的周期来回漂移。用径向渐变而不是模糊，GPU 开销小；
/// 串流时由调用方移除（不在画面下面空转），系统开了"减弱动态效果"时静止。
/// 弹出页用 animated: false 的静止版本做底，和首页同一个色调
struct AuroraBackground: View {
    var animated = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drift = false

    var body: some View {
        GeometryReader { geo in
            let s = max(geo.size.width, geo.size.height)
            ZStack {
                Theme.base
                blob(Theme.purple, size: s * 0.95, opacity: 0.75)
                    .offset(x: drift ? s * 0.12 : -s * 0.32, y: drift ? s * 0.02 : -s * 0.28)
                    .animation(motion(22), value: drift)
                blob(Theme.blue, size: s * 0.85, opacity: 0.7)
                    .offset(x: drift ? -s * 0.02 : s * 0.38, y: drift ? -s * 0.2 : s * 0.02)
                    .animation(motion(26), value: drift)
                blob(Theme.cyan, size: s * 0.7, opacity: 0.4)
                    .offset(x: drift ? -s * 0.25 : s * 0.05, y: drift ? s * 0.12 : s * 0.4)
                    .animation(motion(30), value: drift)
                // 下沉暗角：卡片所在的下半部分更暗，字更清楚
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .drawingGroup()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear { if animated && !reduceMotion { drift = true } }
    }

    private func motion(_ seconds: Double) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: seconds).repeatForever(autoreverses: true)
    }

    private func blob(_ color: Color, size: CGFloat, opacity: Double) -> some View {
        Circle()
            .fill(RadialGradient(colors: [color.opacity(opacity), color.opacity(0)],
                                 center: .center, startRadius: 0, endRadius: size / 2))
            .frame(width: size, height: size)
            .blendMode(.screen)
    }
}

// MARK: - 玻璃

extension View {
    /// 半透明玻璃底：系统 26 起用 Liquid Glass，更早的系统退回磨砂材质 + 细描边
    @ViewBuilder
    func glassPanel<S: InsettableShape>(_ shape: S) -> some View {
        if #available(iOS 26, macOS 26, tvOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.06)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                                            lineWidth: 1))
        }
    }

    func glassPanel(cornerRadius: CGFloat = 24) -> some View {
        glassPanel(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 首页主机卡片：玻璃底；选中（遥控焦点 / 鼠标悬停）时放大、阴影加深，按下时略缩
struct GlassCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassCardBody(configuration: configuration)
    }
}

private struct GlassCardBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    private static let radius: CGFloat = 28
    private var lifted: Bool { focused || hovering }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        configuration.label
            .glassPanel(shape)
            .overlay(shape.strokeBorder(.white.opacity(lifted ? 0.55 : 0), lineWidth: 2))
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? 0.97 : (lifted ? 1.06 : 1))
            .shadow(color: .black.opacity(lifted ? 0.5 : 0.25), radius: lifted ? 30 : 12, y: lifted ? 18 : 6)
            .animation(.spring(response: 0.35, dampingFraction: 0.75), value: lifted)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            #if os(tvOS)
            // 遥控器触控板轻扫时的视差倾斜和高光（tvOS 17 起的系统效果）
            .hoverEffect(.highlight)
            #else
            .onHover { hovering = $0 }
            #endif
    }
}

// MARK: - 小部件

/// 主机状态灯；"已开机"时外圈一圈圈向外扩散，像呼吸
struct StatusDot: View {
    let color: Color
    var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Circle().fill(color)
            .frame(width: 14, height: 14)
            .background {
                if pulsing && !reduceMotion {
                    Circle().stroke(color, lineWidth: 2)
                        .scaleEffect(pulse ? 2.4 : 1)
                        .opacity(pulse ? 0 : 0.8)
                        .animation(.easeOut(duration: 1.8).repeatForever(autoreverses: false), value: pulse)
                        .onAppear { pulse = true }
                }
            }
    }
}

/// App 标志：紫蓝渐变圆角方块上，一个开口圆环（C）包住播放三角，缺口处一个圆点。
/// 坐标按 1024 画布设计，和 Tools/make-icons.swift 生成的 App 图标一致
struct LogoMark: View {
    var size: CGFloat = 44
    /// App 图标由系统裁圆角，图标里不画；界面里用的小标志自己带圆角
    var rounded = true

    var body: some View {
        let u = size / 1024
        ZStack {
            Rectangle().fill(Theme.brandGradient)
            LinearGradient(colors: [.white.opacity(0.35), .clear], startPoint: .top, endPoint: .center)
            Circle()
                .trim(from: 0.1, to: 0.9)
                .stroke(LinearGradient(colors: [Color(red: 0.73, green: 0.95, blue: 1), .white],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        style: StrokeStyle(lineWidth: 84 * u, lineCap: .round))
                .frame(width: 600 * u, height: 600 * u)
            PlayTriangle()
                .fill(.white)
                .overlay(PlayTriangle().stroke(.white, style: StrokeStyle(lineWidth: 44 * u, lineJoin: .round)))
                .frame(width: 236 * u, height: 284 * u)
                .offset(x: (558 - 512) * u)
            Circle().fill(.white)
                .frame(width: 80 * u, height: 80 * u)
                .offset(x: (800 - 512) * u)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: rounded ? size * 0.2227 : 0, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// 尖朝右的播放三角，铺满所给的框
struct PlayTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}
