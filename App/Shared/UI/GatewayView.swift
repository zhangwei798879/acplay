import SwiftUI
import CoreImage.CIFilterBuiltins

/// 更多 → 远程连接（家里的 NAS 网关）：填地址和口令，测一下能不能连上
struct GatewayView: View {
    /// 扫码打开的 acplay://gateway 链接：打开页面就填好并测试保存
    var incoming: GatewayConfig? = nil
    var onDone: () -> Void

    @State private var address = GatewayConfig.saved?.address ?? ""
    @State private var token = GatewayConfig.saved?.token ?? ""
    @State private var status = ""
    @State private var isError = false
    @State private var busy = false
    @State private var hasSaved = GatewayConfig.saved != nil
    @State private var showQR = false
    @State private var scanning = false
    @State private var handledIncoming = false
    @State private var remoteDirect = RemoteDirect.enabled

    var body: some View {
        #if os(iOS)
        // 扫码画面直接放在本页里：在弹出页上再盖一层全屏扫码，关掉时会把这一页也一起关掉（11-16 iPad 实测扫完回到首页、看不到结果）
        if scanning {
            QRScannerSheet { text in
                scanning = false
                guard let text else { return }
                guard let url = URL(string: text), let config = GatewayConfig(shareURL: url) else {
                    status = String(localized: "这不是 ACPlay 远程连接的二维码")
                    isError = true
                    return
                }
                address = config.address
                token = config.token
                save(fromScan: true)
            }
            .frame(minHeight: 420)
        } else {
            form
        }
        #else
        form
        #endif
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("远程连接").font(.title2).bold()
            Text("不在家时，由家里 NAS 上的 ACPlay 网关帮你查看主机状态、唤醒待机的主机。在家时按\u{201C}自动查找\u{201D}即可，也可以手动填写地址和口令。")
                .foregroundStyle(.secondary)
            TextField("网关地址，例如 192.168.1.20:9310", text: $address)
                .numericKeyboard(allowPunctuation: true)
            SecureField("口令", text: $token)
            if !status.isEmpty {
                Text(status).foregroundStyle(isError ? .orange : .green)
            }
            // 远程直连总开关（V0）：关掉就回到只用局域网 / Tailscale / 端口转发
            Toggle(isOn: $remoteDirect) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("不在家时自动直连")
                    Text("人在外面时经打洞直接连到家里的网关，不需要 Tailscale，也不经过任何中转服务器。连接有问题时可以关掉，回到原来的方式。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .onChange(of: remoteDirect) { _, on in RemoteDirect.enabled = on }
            if showQR, let saved = GatewayConfig.saved, let image = Self.qrImage(saved.shareURL.absoluteString) {
                HStack(alignment: .top, spacing: 20) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none).resizable()
                        .frame(width: 220, height: 220)
                        .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 8))
                    Text("用另一台设备添加：在那台设备的 ACPlay → 更多 → 远程连接 里点\u{201C}扫码添加\u{201D}，对准这个二维码。\n\n二维码里含网关口令，只给自己的设备扫。")
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 24) {
                Button(String(localized: "自动查找")) { discover() }
                    .disabled(busy)
                #if os(iOS)
                // iOS 系统相机不认 acplay:// 链接（11-16 iPad 实测"未找到可用数据"），在 App 里扫
                Button(String(localized: "扫码添加")) { scanning = true }
                    .disabled(busy)
                #endif
                Button(busy ? String(localized: "正在测试…") : String(localized: "测试并保存")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || address.isEmpty || token.isEmpty)
                if hasSaved {
                    Button(showQR ? String(localized: "收起二维码") : String(localized: "扫码添加到其他设备")) { showQR.toggle() }
                        .disabled(busy)
                    Button("关闭远程连接", role: .destructive) {
                        GatewayConfig.saved = nil
                        hasSaved = false
                        showQR = false
                        address = ""
                        token = ""
                        status = String(localized: "已关闭")
                        isError = false
                    }
                }
                Spacer()
                // "完成"：填了新地址/口令就先测试保存、成功再关（11-16 安卓上用户填完直接点完成，以为保存了，其实没存）
                Button("完成") {
                    let saved = GatewayConfig.saved
                    let changed = address.trimmingCharacters(in: .whitespaces) != (saved?.address ?? "")
                        || token.trimmingCharacters(in: .whitespaces) != (saved?.token ?? "")
                    if changed && !address.isEmpty && !token.isEmpty { save(closeOnSuccess: true) } else { onDone() }
                }
                .disabled(busy)
            }
        }
        .onAppear {
            // 扫码进来：填好并测试保存，页面留着显示结果（11-16 安卓上用户反馈扫完直接关、不知道成没成功）
            // 扫码画面和表单来回切换会再触发 onAppear，只处理一次
            guard let incoming, !handledIncoming else { return }
            handledIncoming = true
            address = incoming.address
            token = incoming.token
            save(fromScan: true)
        }
    }

    static func qrImage(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// 在家时在局域网里找网关，找到就填好并测试保存
    private func discover() {
        busy = true
        status = String(localized: "正在家里的网络里查找网关…")
        isError = false
        Task {
            if let found = await GatewayDiscovery.find() {
                address = found.address
                token = found.token
                busy = false
                save()
            } else {
                status = String(localized: "没找到网关：请确认在家里的网络，并且 NAS 上的 ACPlay 网关已启动")
                isError = true
                busy = false
            }
        }
    }

    /// fromScan：扫码来的地址口令一定对，现在连不上（不在家、没开 Tailscale）也先存下，网络通了就能用（11-16 用户决定）
    private func save(closeOnSuccess: Bool = false, fromScan: Bool = false) {
        let config = GatewayConfig(address: address.trimmingCharacters(in: .whitespaces), token: token.trimmingCharacters(in: .whitespaces))
        busy = true
        status = ""
        Task {
            do {
                try await Gateway.ping(config)
                GatewayConfig.saved = config
                hasSaved = true
                if closeOnSuccess { busy = false; onDone(); return }
                status = String(localized: "已连上网关，已保存")
                isError = false
            } catch Gateway.Failure.unauthorized {
                status = String(localized: "口令不对")
                isError = true
            } catch {
                if fromScan {
                    GatewayConfig.saved = config
                    hasSaved = true
                    status = String(localized: "已保存。现在连不上网关：回到家里的网络，或打开 Tailscale 后就能用。")
                } else {
                    status = String(localized: "连不上网关：请检查地址，以及这台设备能不能访问到家里的网络")
                }
                isError = true
            }
            busy = false
        }
    }
}

#if os(iOS)
import AVFoundation
import VisionKit

/// App 内扫码（VisionKit 系统扫码界面，A12 及以上）。先要相机权限，拒绝过就提示去设置里打开
struct QRScannerSheet: View {
    var onResult: (String?) -> Void
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            if access == .authorized && DataScannerViewController.isSupported {
                Scanner(onCode: { onResult($0) }).ignoresSafeArea()
            } else if access == .notDetermined {
                ProgressView().tint(.white).frame(maxHeight: .infinity)
            } else {
                Text(DataScannerViewController.isSupported
                     ? String(localized: "ACPlay 没有相机权限：请到 设置 → ACPlay 里打开\u{201C}相机\u{201D}。")
                     : String(localized: "这台设备不支持扫码。"))
                    .foregroundStyle(.white).padding(40).frame(maxHeight: .infinity)
            }
            HStack {
                Text("对准另一台设备上 ACPlay\u{201C}远程连接\u{201D}里的二维码").foregroundStyle(.white)
                Spacer()
                Button("取消") { onResult(nil) }.buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.black.opacity(0.5))
        }
        .task {
            if access == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                access = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }

    private struct Scanner: UIViewControllerRepresentable {
        var onCode: (String) -> Void

        func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

        func makeUIViewController(context: Context) -> DataScannerViewController {
            let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                    qualityLevel: .balanced, recognizesMultipleItems: false,
                                                    isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)
            scanner.delegate = context.coordinator
            try? scanner.startScanning()
            return scanner
        }

        func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

        static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
            scanner.stopScanning()
        }

        final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            let onCode: (String) -> Void
            private var done = false
            init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

            func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
                guard !done else { return }
                for case .barcode(let code) in items {
                    if let text = code.payloadStringValue {
                        done = true
                        scanner.stopScanning()
                        onCode(text)
                        return
                    }
                }
            }
        }
    }
}
#endif
