import SwiftUI
import VideoToolbox

/// 首页的"电脑"一栏：已配对的电脑在前，局域网里发现但没配对的在后
struct PCSection: View {
    @ObservedObject var discovery: PCDiscovery
    var onPlay: (PCStreamTarget) -> Void
    var onMessage: (String) -> Void

    @ObservedObject private var store = PCHostStore.shared
    @Environment(\.compactPage) private var compact
    @State private var pairing: PCDiscovery.Found?
    @State private var choosing: (host: PCHost, info: PCClient.ServerInfo)?
    @State private var showApps = false
    @State private var replaced: PCHost?   // 重新配对前删掉的记录，配对时先查电脑是否其实还认这台设备

    private var hosts: [PCHost] { store.hosts }

    private var unpaired: [PCDiscovery.Found] {
        discovery.found.values.filter { found in !hosts.contains { $0.id == found.info.uniqueID } }
            .sorted { $0.info.hostname < $1.info.hostname }
    }

    // 弹窗挂在始终存在的容器上：局域网刷新偶尔漏掉电脑时这一栏会消失，弹窗不能跟着被关掉（配对会被打断、重来）
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !hosts.isEmpty || !unpaired.isEmpty { section }
        }
        .pageSheet(item: $pairing) { found in
            PCPairView(found: found, known: hosts.first { $0.id == found.id } ?? replaced) { host in
                store.save(host)
                Log.core.info("pc saved \(host.id, privacy: .public), stored \(hosts.map(\.id), privacy: .public)")
                replaced = nil
                pairing = nil
                onMessage(String(localized: "已配对 \(host.name)"))
            }
            .padding(.pagePadding)
            .sheetLayout(minWidth: 620)
        }
        .pageSheet(isPresented: $showApps) {
            if let choosing {
                PCAppsView(host: choosing.host, info: choosing.info) { target in
                    showApps = false
                    onPlay(target)
                } onRepair: {
                    repair(choosing.host, info: choosing.info)
                } onCancel: { showApps = false }
                .padding(.pagePadding)
                .sheetLayout(minWidth: 620)
            }
        }
    }

    private var section: some View {
            VStack(alignment: .leading, spacing: compact ? 2 : CGFloat.cardSpacing) {
                Text("电脑").font(compact ? .headline : .title3).bold()
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 48) {
                        // 两类卡片的 id 都是电脑的 uniqueid，同一个 HStack 里必须区分开，
                        // 否则配对后 SwiftUI 把它当成同一张卡片，内容停在"未配对"（实测）
                        ForEach(hosts, id: \.pairedCardID) { host in
                            let info = discovery.found[host.id]?.info
                            Button { open(host, info: info) } label: {
                                PCCardView(name: host.name, status: info.map { $0.busy ? String(localized: "游戏运行中") : String(localized: "在线") }
                                    ?? String(localized: "未找到"), online: info != nil, paired: true)
                            }
                            .hostCardButtonStyle()
                            .contextMenu {
                                Button("删除这台电脑", role: .destructive) {
                                    store.delete(id: host.id)
                                }
                            }
                        }
                        ForEach(unpaired, id: \.unpairedCardID) { found in
                            Button { pairing = found } label: {
                                PCCardView(name: found.info.hostname, status: String(localized: "在线"), online: true, paired: false)
                            }
                            .hostCardButtonStyle()
                        }
                    }
                    .padding(.vertical, compact ? 8 : CGFloat.cardRowPadding)
                }
                .scrollClipDisabled()
                .fixedSize(horizontal: false, vertical: true)
                .focusGroup()
            }
    }

    private func open(_ host: PCHost, info: PCClient.ServerInfo?) {
        guard let info else {
            onMessage(String(localized: "找不到 \(host.name)：请确认电脑开着、Sunshine 正在运行，并且和本机在同一个网络"))
            return
        }
        choosing = (host, info)
        showApps = true
    }

    /// 电脑那边已经不认这台设备（被取消配对等）：删掉本地记录，直接进入配对
    private func repair(_ host: PCHost, info: PCClient.ServerInfo) {
        Log.core.info("pc repair \(host.name, privacy: .public)")
        replaced = host
        store.delete(id: host.id)
        showApps = false
        let found = discovery.found[host.id] ?? PCDiscovery.Found(address: host.address, info: info)
        Task {
            try? await Task.sleep(for: .milliseconds(600))   // 等上一个弹窗收起再弹配对
            pairing = found
        }
    }
}

private extension PCHost {
    var pairedCardID: String { "paired-" + id }
}

private extension PCDiscovery.Found {
    var unpairedCardID: String { "found-" + id }
}

private struct PCCardView: View {
    let name: String
    let status: String
    let online: Bool
    let paired: Bool
    @Environment(\.compactPage) private var compact

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : CGFloat.cardSpacing) {
            if !compact {
                Image(systemName: "desktopcomputer")
                    .font(.cardIcon)
                    .foregroundStyle(.white.opacity(online ? 0.95 : 0.5))
            }
            Text(name).font(.title3).bold().lineLimit(1).minimumScaleFactor(0.7)
            HStack(spacing: 10) {
                StatusDot(color: online ? .green : .gray, pulsing: online && paired)
                Text(status)
            }
            .foregroundStyle(.secondary)
            Text(paired ? String(localized: "按下选择游戏") : String(localized: "未配对 · 按下开始配对"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(compact ? 14 : CGFloat.cardPadding)
        // 电脑名常见 "LAPTOP-XXXXXXXX" 这样十几个字符；高度随内容，避免电视上最后一行被裁
        .frame(width: compact ? 300 : 460, alignment: .topLeading)
        .frame(minHeight: compact ? 0 : 200, alignment: .topLeading)
        .opacity(online ? 1 : 0.6)
        .contentShape(Rectangle())
    }
}

/// 配对：App 显示 4 位 PIN，用户在电脑的 Sunshine 网页里输入
struct PCPairView: View {
    let found: PCDiscovery.Found
    var known: PCHost?
    var onPaired: (PCHost) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pin = String(format: "%04d", Int.random(in: 0...9999))
    @State private var status = ""
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("配对 \(found.info.hostname)").font(.title).bold()
            Text("在电脑上打开 Sunshine 网页（\(sunshineURL)）→ PIN，输入下面的数字：")
                .foregroundStyle(.secondary)
            Text(pin).font(.system(size: 72, weight: .bold, design: .monospaced))
            if !status.isEmpty { Text(status).foregroundStyle(failed ? .red : .secondary) }
            HStack(spacing: 24) {
                if failed {
                    Button("重试") {
                        pin = String(format: "%04d", Int.random(in: 0...9999))
                        attempt += 1
                    }
                }
                Button("取消") { dismiss() }
            }
        }
        .task(id: attempt) { await pair() }
    }

    private var sunshineURL: String { "https://\(found.address):47990" }

    private func pair() async {
        failed = false
        status = String(localized: "等待在电脑上输入 PIN…")
        guard let identity = PCIdentity.loadOrCreate() else {
            failed = true
            status = String(localized: "无法生成本机证书")
            return
        }
        // 电脑其实还认这台设备时不再配对：旧版 Sunshine 遇到同一证书的重复记录会把这台设备整个拒掉
        if let certPEM = await PCClient(address: found.address, identity: identity,
                                        pinnedServerCertDER: known?.serverCertDER).checkStillPaired() {
            Log.core.info("pc still paired, skip pairing")
            onPaired(PCHost(id: found.info.uniqueID, name: found.info.hostname, address: found.address,
                            serverCertPEM: certPEM, mac: found.info.mac))
            return
        }
        guard !Task.isCancelled else { return }
        let client = PCClient(address: found.address, identity: identity)
        do {
            let result = try await client.pair(pin: pin, deviceName: Self.deviceName, serverMajorVersion: found.info.majorVersion)
            Log.core.info("pc paired \(found.info.hostname, privacy: .public)")
            onPaired(PCHost(id: found.info.uniqueID, name: found.info.hostname, address: found.address,
                            serverCertPEM: result.serverCertPEM, mac: found.info.mac))
        } catch PCClient.Failure.wrongPIN {
            failed = true
            status = String(localized: "PIN 不对，请重试")
        } catch PCClient.Failure.busy {
            failed = true
            status = String(localized: "电脑正在和其他设备配对，请稍后重试")
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            Log.core.error("pc pairing failed: \(String(describing: error), privacy: .public)")
            failed = true
            status = String(localized: "配对没有成功：请确认在 Sunshine 网页里输入了上面的 PIN")
        }
    }

    static var deviceName: String {
        #if os(tvOS)
        "ACPlay Apple TV"
        #elseif os(macOS)
        "ACPlay Mac"
        #else
        "ACPlay iPhone"
        #endif
    }
}

/// 选择要串流的游戏（电脑上 Sunshine 里配置的应用，例如桌面、Steam 大屏幕模式）
struct PCAppsView: View {
    let host: PCHost
    let info: PCClient.ServerInfo
    var onLaunch: (PCStreamTarget) -> Void
    var onRepair: () -> Void
    var onCancel: () -> Void

    @State private var apps: [PCClient.App] = []
    @State private var status = String(localized: "正在读取游戏列表…")
    @State private var needsPairing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(host.name).font(.title).bold()
            if apps.isEmpty { Text(status).foregroundStyle(.secondary) }
            ForEach(apps) { app in
                Button(app.title) { launch(app) }
            }
            if needsPairing { Button("重新配对") { onRepair() } }
            Button("取消") { onCancel() }
        }
        .task { await load() }
    }

    private func load() async {
        guard let identity = PCIdentity.loadOrCreate() else { return }
        do {
            apps = try await PCClient(address: host.address, identity: identity, pinnedServerCertDER: host.serverCertDER).appList()
            if apps.isEmpty { status = String(localized: "电脑上没有可串流的游戏，请在 Sunshine 网页的“应用”里添加") }
        } catch PCClient.Failure.http(401) {
            // Sunshine 不认这张证书：被取消配对，或旧版 Sunshine 里留了重复的配对记录
            needsPairing = true
            status = String(localized: "这台电脑已经不认这台设备了，需要重新配对。如果重新配对后还是这样，请在电脑的 Sunshine 网页 → Troubleshooting → Unpair Devices 里删掉旧记录，或者把 Sunshine 更新到最新版")
        } catch let error as URLError {
            // 连不上（电脑重启、Sunshine 没开）不是配对问题，不能引导用户删掉配对
            Log.core.error("pc applist failed: \(String(describing: error), privacy: .public)")
            status = String(localized: "连不上电脑：请确认电脑和本机在同一个网络，防火墙没有拦截 Sunshine")
        } catch {
            Log.core.error("pc applist failed: \(String(describing: error), privacy: .public)")
            needsPairing = true
            status = String(localized: "读取游戏列表失败：可能需要重新配对这台电脑")
        }
    }

    private func launch(_ app: PCClient.App) {
        guard let identity = PCIdentity.loadOrCreate() else { return }
        let hevc = info.codecModeSupport & Int(SCM_HEVC) != 0 && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        onLaunch(PCStreamTarget(host: host, app: app, info: info, identity: identity, hevc: hevc, bitrateKbps: 20000))
    }
}

/// 手动添加电脑：输入 IP，查到后出现在首页"电脑"一栏里，再点卡片配对
struct AddPCView: View {
    @ObservedObject var discovery: PCDiscovery
    var onDone: () -> Void

    @State private var address = ""
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("添加电脑").font(.title).bold()
            Text("电脑上需要先安装并运行免费的 Sunshine（lizardbyte.dev）；Windows 电脑要用手柄玩，还需要安装免费的 ViGEmBus 驱动，并在 Sunshine 网页的 Configuration → Input 里选中它。输入电脑的 IP 地址：")
                .foregroundStyle(.secondary)
            TextField("例如 192.168.1.20", text: $address)
                .numericKeyboard(allowPunctuation: true)
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            HStack(spacing: 24) {
                Button(busy ? String(localized: "正在查找…") : String(localized: "添加")) { add() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                Button("取消") { onDone() }
            }
        }
    }

    private func add() {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard Pairing.isValidAddress(address) else {
            status = String(localized: "地址格式不对，应类似 192.168.1.20")
            return
        }
        busy = true
        Task {
            let found = await discovery.probe(address)
            busy = false
            if found != nil {
                onDone()
            } else {
                status = String(localized: "这个地址上没有找到 Sunshine：请确认电脑开着、Sunshine 正在运行")
            }
        }
    }
}
