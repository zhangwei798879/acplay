import AVFoundation
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 首页背景（11-19）：默认"流光"，或内置的 4K 画面（开源动画 Sol Levante / Sintel 的单帧，
/// 来源和署名见 Design/backgrounds/SOURCES.md、Licenses.txt 末尾），或用户自己的图片 / GIF / 视频（第 2 阶段，11-20）。
/// 选择存在本机，每台设备各自设置。弹出页仍用静止流光做底，只有首页换背景。方案见 docs/BACKGROUND_PLAN.md
enum HomeBackgroundChoice {
    static let key = "homeBackground"
    /// 自定义背景每换一次文件就更新，首页据此重新加载（文件名不变）
    static let stampKey = "homeBackgroundStamp"
    static let aurora = "aurora"
    static let custom = "custom"

    /// 内置背景，顺序即选择页顺序；文件是 Resources/Backgrounds/bg-<id>.jpg（3840×2160）和 bg-<id>-thumb.jpg
    static let builtIn: [(id: String, name: LocalizedStringResource)] = [
        ("stone-orb", "石阵光球"), ("volcano", "紫焰火山"), ("planet-rise", "星球日出"),
        ("sunset-branches", "落日枝影"), ("cosmos", "星海"), ("sky-bird", "晴空飞鸟"),
        ("sunset-tower", "落日塔楼"), ("city", "古城"), ("cliff", "山崖"), ("ruins", "废墟"),
    ]
}

// MARK: - 自定义背景文件

/// 用户自己的背景：只留一份，存在 Application Support/Backgrounds/custom.<扩展名>。
/// 图片缩到长边 3840 转 JPEG；GIF、视频原样保存（视频静音循环播放）。第 3 阶段的扫码上传也存到这里
enum CustomBackground {
    enum Kind { case image, gif, video }

    enum SaveError: LocalizedError {
        case tooLarge, unsupported
        var errorDescription: String? {
            switch self {
            case .tooLarge: String(localized: "文件太大：背景图片或视频不能超过 50 MB")
            case .unsupported: String(localized: "不支持这个文件：请选择图片、GIF 或视频")
            }
        }
    }

    static let maxBytes = 50 * 1024 * 1024

    /// tvOS 的 App 只能写缓存目录（写 Application Support 报"没有权限"，11-20 Apple TV 实测）；
    /// 系统空间紧张时可能清掉缓存，那时首页自动退回流光，重新上传即可
    static var directory: URL {
        #if os(tvOS)
        let base = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let base = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        return FileManager.default.urls(for: base, in: .userDomainMask)[0]
            .appendingPathComponent("Backgrounds", isDirectory: true)
    }

    static var current: (url: URL, kind: Kind)? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              let name = names.first(where: { $0.hasPrefix("custom.") }) else { return nil }
        let url = directory.appendingPathComponent(name)
        switch url.pathExtension.lowercased() {
        case "jpg": return (url, .image)
        case "gif": return (url, .gif)
        default: return (url, .video)
        }
    }

    /// 保存一份新背景（替换旧的）。source 是可读的本地文件
    static func save(from source: URL, type: UTType) throws {
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > maxBytes { throw SaveError.tooLarge }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let incoming: URL
        if type.conforms(to: .gif) {
            incoming = directory.appendingPathComponent("incoming.gif")
            try? fm.removeItem(at: incoming)
            try fm.copyItem(at: source, to: incoming)
        } else if type.conforms(to: .movie) {
            let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased()
            incoming = directory.appendingPathComponent("incoming.\(ext)")
            try? fm.removeItem(at: incoming)
            try fm.copyItem(at: source, to: incoming)
        } else if type.conforms(to: .image) {
            incoming = directory.appendingPathComponent("incoming.jpg")
            try? fm.removeItem(at: incoming)
            try writeJPEG(from: source, to: incoming)
        } else {
            throw SaveError.unsupported
        }
        // 换上新文件：先删旧的 custom.*，再改名
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix("custom.") {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        try fm.moveItem(at: incoming, to: directory.appendingPathComponent("custom." + incoming.pathExtension))
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: HomeBackgroundChoice.stampKey)
        UserDefaults.standard.set(HomeBackgroundChoice.custom, forKey: HomeBackgroundChoice.key)
    }

    private static func writeJPEG(from source: URL, to target: URL) throws {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 3840,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let dest = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw SaveError.unsupported }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw SaveError.unsupported }
    }
}

// MARK: - 首页背景

/// 首页背景：按设置显示流光、图片、GIF 或视频；上面加压暗渐变，标题和主机卡上的字要看得清
struct HomeBackground: View {
    @AppStorage(HomeBackgroundChoice.key) private var choice = HomeBackgroundChoice.aurora
    @AppStorage(HomeBackgroundChoice.stampKey) private var stamp = 0.0

    var body: some View {
        if choice == HomeBackgroundChoice.custom, let custom = CustomBackground.current {
            dimmed {
                switch custom.kind {
                case .image:
                    if let image = BackgroundImages.full(file: custom.url, key: "custom-\(stamp)") { still(image) }
                case .gif: AnimatedImage(url: custom.url)
                case .video: LoopingVideo(url: custom.url)
                }
            }
            .id(stamp)
        } else if choice != HomeBackgroundChoice.aurora, choice != HomeBackgroundChoice.custom,
                  let image = BackgroundImages.full(choice) {
            dimmed { still(image) }
        } else {
            AuroraBackground()
        }
    }

    private func still(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFill()
    }

    private func dimmed<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let picture = content()
        return GeometryReader { geo in
            ZStack {
                Theme.base
                picture
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .overlay {
                LinearGradient(stops: [.init(color: .black.opacity(0.5), location: 0),
                                       .init(color: .black.opacity(0.2), location: 0.35),
                                       .init(color: .black.opacity(0.7), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// GIF：ImageIO 自带的逐帧回调（在主线程调用），离开首页就停
private struct AnimatedImage: View {
    let url: URL
    @State private var frame: CGImage?
    @State private var token = StopToken()

    final class StopToken { var stopped = false }

    var body: some View {
        Group {
            if let frame { Image(decorative: frame, scale: 1).resizable().scaledToFill() } else { Color.clear }
        }
        .onAppear {
            let current = StopToken()
            token = current
            CGAnimateImageAtURLWithBlock(url as CFURL, nil) { _, image, stop in
                if current.stopped { stop.pointee = true; return }
                frame = image
            }
        }
        .onDisappear { token.stopped = true }
    }
}

/// 视频：静音循环，铺满裁切。首页用"可与其他声音混放"的音频模式，不打断用户在听的音乐；不阻止自动锁屏。
/// 串流开始时 Platform.activatePlaybackAudio 会改回播放模式
private struct LoopingVideo: View {
    let url: URL

    var body: some View {
        PlayerLayerView(url: url)
    }
}

#if os(macOS)
private struct PlayerLayerView: NSViewRepresentable {
    let url: URL
    func makeCoordinator() -> VideoLoop { VideoLoop(url: url) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: context.coordinator.player)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        context.coordinator.player.play()
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: VideoLoop) { coordinator.player.pause() }
}
#else
private final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct PlayerLayerView: UIViewRepresentable {
    let url: URL
    func makeCoordinator() -> VideoLoop { VideoLoop(url: url) }
    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = context.coordinator.player
        view.playerLayer.videoGravity = .resizeAspectFill
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback { try? session.setCategory(.ambient) }
        context.coordinator.player.play()
        return view
    }
    func updateUIView(_ view: PlayerUIView, context: Context) {}
    static func dismantleUIView(_ view: PlayerUIView, coordinator: VideoLoop) { coordinator.player.pause() }
}
#endif

private final class VideoLoop {
    let player = AVQueuePlayer()
    private let looper: AVPlayerLooper

    init(url: URL) {
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        player.isMuted = true
        #if !os(macOS)
        player.preventsDisplaySleepDuringVideoPlayback = false
        #endif
    }
}

// MARK: - 读图

/// 读背景图。整图按屏幕长边缩小解码：iPhone 上直接解 4K 原图要多占约 30 MB 内存
@MainActor
enum BackgroundImages {
    private static var cached: (key: String, image: CGImage)?

    static func full(_ id: String) -> CGImage? {
        guard let url = Bundle.main.url(forResource: "bg-\(id)", withExtension: "jpg") else { return nil }
        return full(file: url, key: id)
    }

    static func full(file url: URL, key: String) -> CGImage? {
        if let cached, cached.key == key { return cached.image }
        guard let image = load(url, maxPixels: screenPixels) else { return nil }
        cached = (key, image)
        return image
    }

    static func thumb(_ id: String) -> CGImage? {
        Bundle.main.url(forResource: "bg-\(id)-thumb", withExtension: "jpg").flatMap { load($0, maxPixels: 512) }
    }

    /// 自定义背景的缩略图：图片 / GIF 取第一帧，视频取开头一帧
    static func customThumb(_ custom: (url: URL, kind: CustomBackground.Kind)) async -> CGImage? {
        switch custom.kind {
        case .image, .gif: return load(custom.url, maxPixels: 512)
        case .video:
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: custom.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 512, height: 512)
            return try? await generator.image(at: .zero).image
        }
    }

    static func load(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static var screenPixels: Int {
        #if os(macOS)
        let side = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 3840
        #else
        let bounds = UIScreen.main.nativeBounds
        let side = max(bounds.width, bounds.height)
        #endif
        return min(3840, Int(side))
    }
}

// MARK: - 选择页

/// 选背景（首页"更多"→"背景"）：点一下立即生效。iPhone / iPad / Mac 可以从相册或文件选自己的图片、GIF、视频；
/// 电视没有相册，第 3 阶段改为扫码从手机上传
struct BackgroundPickerView: View {
    var onDone: () -> Void
    @AppStorage(HomeBackgroundChoice.key) private var choice = HomeBackgroundChoice.aurora
    @AppStorage(HomeBackgroundChoice.stampKey) private var stamp = 0.0
    @State private var customThumb: CGImage?
    @State private var hasCustom = CustomBackground.current != nil
    @State private var saving = false
    @State private var uploading = false
    @State private var errorText: String?
    #if !os(tvOS)
    @State private var photoItem: PhotosPickerItem?
    @State private var importing = false
    #endif

    #if os(tvOS)
    private let tileWidth: CGFloat = 300   // 一屏 5 列 × 3 行放下全部（11-20 Apple TV 实测 360 宽显示不全）
    #elseif os(iOS)
    private let tileWidth: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? 170 : 220
    #else
    private let tileWidth: CGFloat = 220
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 20) {
                Text("背景").font(.title).bold()
                Spacer()
                #if !os(tvOS)
                if saving { ProgressView() }
                PhotosPicker(selection: $photoItem, matching: .any(of: [.images, .videos])) {
                    Label("从相册选择", systemImage: "photo.on.rectangle")
                }
                .disabled(saving)
                Button { importing = true } label: { Label("从文件选择", systemImage: "folder") }
                    .disabled(saving)
                #endif
                Button { uploading.toggle() } label: {
                    Label(uploading ? "返回背景列表" : "扫码上传", systemImage: uploading ? "square.grid.2x2" : "qrcode")
                }
                Button("完成") { onDone() }
            }
            if let errorText {
                Text(errorText).foregroundStyle(.red)
            }
            // 扫码上传嵌在本页显示，不再弹第二层（iPad 上弹窗套弹窗会一起被关掉，11-16 实测）
            if uploading {
                BackgroundUploadView()
            } else {
                grid
            }
            Text("内置画面取自开源动画 Sol Levante（CC BY 4.0）和 Sintel（CC BY 3.0），署名见\u{201C}关于\u{201D}→\u{201C}开源许可\u{201D}。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.pagePadding)
        #if DEBUG
        // 调试：-AnyPlayOpenSheet backgroundUpload 打开就进扫码上传
        .onAppear { if UserDefaults.standard.string(forKey: "AnyPlayOpenSheet") == "backgroundUpload" { uploading = true } }
        #endif
        .task(id: stamp) {
            hasCustom = CustomBackground.current != nil
            customThumb = await CustomBackground.current.asyncMap { await BackgroundImages.customThumb($0) } ?? nil
        }
        #if !os(tvOS)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task { await importPhoto(item) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image, .movie]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let type = UTType(filenameExtension: url.pathExtension) ?? .data
            store { try CustomBackground.save(from: url, type: type) }
        }
        #endif
    }

    #if !os(tvOS)
    /// 相册：GIF、视频要拿原文件（拿成普通图片会丢动画），先按类型判断再取文件
    private func importPhoto(_ item: PhotosPickerItem) async {
        saving = true
        defer { saving = false }
        let types = item.supportedContentTypes
        do {
            if types.contains(where: { $0.conforms(to: .gif) }), let file = try await item.loadTransferable(type: PickedGIF.self) {
                store { try CustomBackground.save(from: file.url, type: .gif) }
            } else if types.contains(where: { $0.conforms(to: .movie) }), let file = try await item.loadTransferable(type: PickedMovie.self) {
                store { try CustomBackground.save(from: file.url, type: .movie) }
            } else if let file = try await item.loadTransferable(type: PickedImage.self) {
                store { try CustomBackground.save(from: file.url, type: .image) }
            } else {
                errorText = CustomBackground.SaveError.unsupported.errorDescription
            }
        } catch {
            errorText = CustomBackground.SaveError.unsupported.errorDescription
        }
    }
    #endif

    private func store(_ save: () throws -> Void) {
        do {
            try save()
            errorText = nil
            choice = HomeBackgroundChoice.custom
            stamp = UserDefaults.standard.double(forKey: HomeBackgroundChoice.stampKey)
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? CustomBackground.SaveError.unsupported.errorDescription
        }
    }

    /// iPhone 的弹出页外面已经套了滚动视图（sheetLayout）；电视和 Mac 在这里自己滚，遥控器移到下一行时跟着滚
    @ViewBuilder
    private var grid: some View {
        #if os(iOS)
        tiles
        #else
        ScrollView(.vertical) { tiles.padding(12) }
        #endif
    }

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 24)], spacing: 24) {
            if hasCustom {
                tile(HomeBackgroundChoice.custom, name: "我的背景") {
                    if let customThumb {
                        Image(decorative: customThumb, scale: 1).resizable().scaledToFill()
                    } else {
                        Color.gray.opacity(0.3)
                    }
                }
            }
            tile(HomeBackgroundChoice.aurora, name: "流光（默认）") {
                AuroraBackground(animated: false)
            }
            ForEach(HomeBackgroundChoice.builtIn, id: \.id) { item in
                tile(item.id, name: item.name) {
                    if let thumb = BackgroundImages.thumb(item.id) {
                        Image(decorative: thumb, scale: 1).resizable().scaledToFill()
                    } else {
                        Color.gray
                    }
                }
            }
        }
        .focusGroup()
    }

    private func tile<Preview: View>(_ id: String, name: LocalizedStringResource,
                                     @ViewBuilder preview: () -> Preview) -> some View {
        let selected = choice == id
        return Button {
            choice = id
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { preview() }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(selected ? Theme.accent : .white.opacity(0.15), lineWidth: selected ? 4 : 1)
                    }
                    .overlay(alignment: .topTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.white, Theme.accent)
                                .padding(8)
                        }
                    }
                Text(name).font(.callout).foregroundStyle(selected ? .primary : .secondary)
            }
        }
        #if os(tvOS)
        .buttonStyle(.borderless)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#if !os(tvOS)
/// 相册取出的文件先复制到临时目录（系统给的路径在回调结束后就失效）
private func copyToTemp(_ received: ReceivedTransferredFile) throws -> URL {
    let target = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension(received.file.pathExtension)
    try FileManager.default.copyItem(at: received.file, to: target)
    return target
}

private struct PickedImage: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { PickedImage(url: try copyToTemp($0)) }
    }
}

private struct PickedGIF: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .gif) { PickedGIF(url: try copyToTemp($0)) }
    }
}

private struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { PickedMovie(url: try copyToTemp($0)) }
    }
}
#endif

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        switch self {
        case .some(let value): return await transform(value)
        case .none: return nil
        }
    }
}

// MARK: - 扫码上传

/// 扫码上传：二维码 + 地址 + 进度。出现时开上传服务，离开就关（BackgroundUploadServer）
struct BackgroundUploadView: View {
    @StateObject private var server = BackgroundUploadServer()

    #if os(tvOS)
    private let qrSize: CGFloat = 420
    #else
    private let qrSize: CGFloat = 240
    #endif

    var body: some View {
        HStack(alignment: .center, spacing: 40) {
            Group {
                if let url = server.pageURL, let image = GatewayView.qrImage(url) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: qrSize, height: qrSize)
                        .padding(16)
                        .background(.white, in: RoundedRectangle(cornerRadius: 16))
                } else {
                    RoundedRectangle(cornerRadius: 16).fill(.white.opacity(0.08))
                        .frame(width: qrSize + 32, height: qrSize + 32)
                        .overlay {
                            if server.state == .starting { ProgressView() }
                            else { Image(systemName: "qrcode").font(.system(size: qrSize / 3)).foregroundStyle(.secondary) }
                        }
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                Text("扫码上传背景").font(.title2).bold()
                Text("手机和这台设备连同一个 Wi-Fi，用相机扫二维码，在打开的网页里选图片、GIF 或视频上传（不超过 50 MB），首页会立即换上。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("iPhone 用 Edge、Chrome 等浏览器打不开时：在 设置 → 隐私与安全性 → 本地网络 里允许这个浏览器，或改用 Safari。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = server.pageURL {
                    #if os(tvOS)
                    Text(url).font(.footnote.monospaced()).foregroundStyle(.secondary)
                    #else
                    Text(url).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    #endif
                }
                switch server.state {
                case .starting, .waiting:
                    EmptyView()
                case .receiving(let progress):
                    ProgressView(value: progress)
                    Text("正在接收 \(Int(progress * 100))%")
                case .done:
                    Label("已换上新背景，可以点\u{201C}完成\u{201D}了", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed(let message):
                    Text(message).foregroundStyle(.red)
                }
                // 服务关了（传完、超时、出错）就收起二维码，要再传点这里生成新的
                if server.pageURL == nil, server.state != .starting {
                    Button("再传一张") { server.start() }
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { server.start() }
        .onDisappear { server.stop() }
        #if DEBUG
        .onChange(of: server.pageURL) { _, url in if let url { debugTrace("background upload page: \(url)") } }
        #endif
    }
}
