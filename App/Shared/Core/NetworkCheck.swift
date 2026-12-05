import Foundation
import Network

/// 开玩前的局域网体检（说明书第 5、6 节）：用发现包测延迟、抖动、丢包，判断网线还是 Wi-Fi，
/// 给出等级、推荐画质和可执行建议。主机侧没有测速服务，开玩前测不了带宽（docs/STAGE2_PLAN.md 第 3 节），
/// 带宽交给串流时 chiaki 的自动降码率。
struct NetworkReport: Equatable {
    enum Grade: Int, Comparable {
        case smooth, playable, marginal, notRecommended

        static func < (a: Grade, b: Grade) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .smooth: return String(localized: "流畅")
            case .playable: return String(localized: "可玩")
            case .marginal: return String(localized: "勉强")
            case .notRecommended: return String(localized: "不建议")
            }
        }
    }

    enum Link: Equatable { case wired, wifi, other, unknown }

    var latencyMs: Double
    var jitterMs: Double
    var lossPercent: Double
    var link: Link
    var grade: Grade
    var height: Int
    var fps: Int
    var advice: [String]

    var summary: String {
        if lossPercent >= 100 { return String(localized: "主机没有回应") }
        let loss = Int(lossPercent.rounded())
        return String(localized: "\(grade.label) · 延迟 \(Int(latencyMs.rounded())) ms · 丢包 \(loss)%")
    }

    /// rtts：每次探测的往返毫秒数，nil 表示丢失
    static func evaluate(rtts: [Double?], link: Link) -> NetworkReport {
        let received = rtts.compactMap { $0 }
        let loss = rtts.isEmpty ? 100 : Double(rtts.count - received.count) / Double(rtts.count) * 100
        guard !received.isEmpty else {
            return NetworkReport(latencyMs: 0, jitterMs: 0, lossPercent: 100, link: link, grade: .notRecommended,
                                 height: 720, fps: 30,
                                 advice: [String(localized: "主机没有回应：请确认主机已开机，并且和本机连在同一个网络")])
        }
        let latency = received.reduce(0, +) / Double(received.count)
        // 抖动：相邻两次往返时间差的平均值（RFC 3550 的思路）
        let jitter = received.count > 1
            ? zip(received, received.dropFirst()).map { abs($1 - $0) }.reduce(0, +) / Double(received.count - 1)
            : 0

        let grade = max(level(latency, [30, 60, 100]), level(jitter, [5, 15, 30]), level(loss, [0.5, 2, 5]))
        let (height, fps): (Int, Int) = switch grade {
        case .smooth: (1080, 60)
        case .playable: (720, 60)
        case .marginal, .notRecommended: (720, 30)
        }

        var advice: [String] = []
        if link == .wifi, jitter >= 5 || loss >= 0.5 {
            advice.append(String(localized: "本机用的是 Wi-Fi，改插网线可以减少卡顿"))
        }
        if latency >= 60 {
            advice.append(String(localized: "延迟偏高：请确认主机和本机连在同一个路由器下，主机最好也插网线"))
        }
        if loss >= 2 {
            advice.append(String(localized: "丢包较多：靠近路由器或改用 5GHz Wi-Fi，关掉同时在下载的设备"))
        }
        return NetworkReport(latencyMs: latency, jitterMs: jitter, lossPercent: loss, link: link, grade: grade,
                             height: height, fps: fps, advice: advice)
    }

    /// 低于第 1 个阈值为流畅，依次类推，高于最后一个为不建议
    private static func level(_ value: Double, _ thresholds: [Double]) -> Grade {
        if value < thresholds[0] { return .smooth }
        if value < thresholds[1] { return .playable }
        if value < thresholds[2] { return .marginal }
        return .notRecommended
    }
}

enum NetworkCheck {
    static let probeCount = 15
    static let probeTimeoutMs = 250

    /// 约 1–4 秒（丢包越多越久，最长 probeCount × 超时）
    static func run(address: String, ps5: Bool) async -> NetworkReport {
        async let link = currentLink()
        let rtts: [Double?] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var raw = [Double](repeating: -1, count: probeCount)
                // PS5 的发现回应故意延迟约 100 ms（有时 200 ms），按它算会把有线网判成"勉强"、降到 720p30；
                // PS5 改测串流端口 9295 的 TCP 握手（实测有线约 2 ms）
                var ok = ps5
                    ? ap_tcp_ping(address, 9295, Int32(probeCount), Int32(probeTimeoutMs), &raw)
                    : ap_ping(address, ps5, Int32(probeCount), Int32(probeTimeoutMs), &raw)
                // PS4 不回应外网（不同网段）来的发现包：一个回应都没有时改测 TCP 9295，远程直连也能体检
                if !ps5, !raw.contains(where: { $0 >= 0 }) {
                    raw = [Double](repeating: -1, count: probeCount)
                    ok = ap_tcp_ping(address, 9295, Int32(probeCount), Int32(probeTimeoutMs), &raw)
                }
                continuation.resume(returning: ok ? raw.map { $0 < 0 ? nil : $0 } : [])
            }
        }
        let report = NetworkReport.evaluate(rtts: rtts, link: await link)
        Log.core.info("network check \(address, privacy: .public): \(report.summary, privacy: .public) jitter=\(report.jitterMs)")
        return report
    }

    /// 主机发现不到时，试试按地址能不能连上串流端口（远程直连：Tailscale / 端口转发 / NAS 网关）
    static func reachable(address: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var raw = [Double](repeating: -1, count: 3)
                let ok = ap_tcp_ping(address, 9295, 3, 800, &raw)
                continuation.resume(returning: ok && raw.contains { $0 >= 0 })
            }
        }
    }

    static func currentLink() async -> NetworkReport.Link {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            var resumed = false
            monitor.pathUpdateHandler = { path in
                guard !resumed else { return }
                resumed = true
                monitor.cancel()
                if path.usesInterfaceType(.wiredEthernet) {
                    continuation.resume(returning: .wired)
                } else if path.usesInterfaceType(.wifi) {
                    continuation.resume(returning: .wifi)
                } else {
                    continuation.resume(returning: path.status == .satisfied ? .other : .unknown)
                }
            }
            monitor.start(queue: DispatchQueue(label: "anyplay.path"))
        }
    }
}
