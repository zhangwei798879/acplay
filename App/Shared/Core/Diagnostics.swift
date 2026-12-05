import Foundation
import OSLog

/// 反馈用的本地诊断包（说明书第 5 节"反馈入口"；接收端未定，先只在本机生成、由用户自己导出）。
/// 只有用户勾选同意才附带设备和日志信息；无论如何都不含 Account ID、注册密钥。
@MainActor
final class Diagnostics {
    static let shared = Diagnostics()

    /// 每台主机最近一次体检结果、最近一次断开原因，由首页和串流页写入
    private(set) var lastReports: [String: NetworkReport] = [:]
    private(set) var lastQuitMessage: String?

    func record(report: NetworkReport, hostID: String) { lastReports[hostID] = report }
    func record(quitMessage: String) { lastQuitMessage = quitMessage }

    /// 生成反馈文本；includeDetails 为 false 时只有用户写的内容和 App 版本
    /// context：发起反馈时的场景，例如"串流中 1080p60"。
    /// logs 由调用方在后台用 recentLogs 读好再传入（读系统日志可能要十几秒，不能卡主线程）
    func build(note: String, includeDetails: Bool, discovered: [DiscoveredHost], context: String? = nil,
               logs: [String] = []) -> String {
        var lines = ["ACPlay 反馈", "时间：\(Self.timestamp())", "App 版本：\(Self.appVersion)", "", "问题描述：", note.isEmpty ? "（未填写）" : note]
        guard includeDetails else { return lines.joined(separator: "\n") }
        if let context { lines += ["", "场景：\(context)"] }

        lines += ["", "== 设备 ==", "型号：\(Self.deviceModel)", "系统：\(ProcessInfo.processInfo.operatingSystemVersionString)"]
        lines += ["", "== 主机 =="]
        let hosts = HostStore.shared.all()
        if hosts.isEmpty { lines.append("（没有已配对的主机）") }
        for host in hosts {
            let seen = HostCards.match(host, in: discovered)
            var line = "\(host.name)：\(host.ps5 ? "PS5" : "PS4") target=\(host.target)"
            if let seen { line += " 固件 \(seen.firmware) \(seen.standby ? "待机" : "开机")" } else { line += " 当前未找到" }
            if let report = lastReports[host.id] {
                line += " | 最近体检：\(report.summary) 抖动 \(Int(report.jitterMs.rounded())) ms \(Self.linkName(report.link))"
            }
            lines.append(line)
        }
        if let lastQuitMessage { lines += ["", "最近一次断开：\(lastQuitMessage)"] }
        lines += ["", "== 最近日志 =="]
        lines += (logs.isEmpty ? ["（没有日志）"] : logs).map(Self.redact)
        return lines.joined(separator: "\n")
    }

    /// 写到本机，返回文件地址（iOS/macOS 用来分享，tvOS 可用 devicectl 取出）
    func save(_ text: String) -> URL? {
        // tvOS 不允许 App 写"文稿"目录，只能写缓存目录（系统空间不足时可能被清掉）
        #if os(tvOS)
        let place = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let place = FileManager.SearchPathDirectory.documentDirectory
        #endif
        guard let dir = FileManager.default.urls(for: place, in: .userDomainMask).first else { return nil }
        let url = dir.appendingPathComponent("ACPlay-反馈-\(Self.timestamp(fileSafe: true)).txt")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            Log.core.error("save feedback failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 本进程最近的 anyplay 日志（只读自己的，系统允许）
    nonisolated static func recentLogs(minutes: Int, limit: Int = 300) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return ["（读取日志失败）"] }
        let since = store.position(date: Date().addingTimeInterval(-Double(minutes) * 60))
        let predicate = NSPredicate(format: "subsystem == %@", "anyplay")
        guard let entries = try? store.getEntries(at: since, matching: predicate) else { return ["（读取日志失败）"] }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let lines = entries.compactMap { $0 as? OSLogEntryLog }.map { "\(formatter.string(from: $0.date)) [\($0.category)] \($0.composedMessage)" }
        return lines.isEmpty ? ["（这段时间没有日志）"] : Array(lines.suffix(limit))
    }

    /// 去掉可能是密钥的内容：16 位以上的十六进制串、12 位以上的 base64 串
    nonisolated static func redact(_ line: String) -> String {
        var text = line
        for pattern in ["\\b[0-9A-Fa-f]{16,}\\b", "[A-Za-z0-9+/]{11,}={1,2}"] {
            text = text.replacingOccurrences(of: pattern, with: "[已隐藏]", options: .regularExpression)
        }
        return text
    }

    nonisolated static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    nonisolated static var deviceModel: String {
        #if os(macOS)
        let key = "hw.model"      // 例如 Mac15,6
        #else
        let key = "hw.machine"    // 例如 AppleTV14,1（模拟器上是 arm64）
        #endif
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        var value = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname(key, &value, &size, nil, 0)
        return String(cString: value)
    }

    private nonisolated static func linkName(_ link: NetworkReport.Link) -> String {
        switch link {
        case .wired: return "网线"
        case .wifi: return "Wi-Fi"
        case .other: return "其他网络"
        case .unknown: return "网络类型未知"
        }
    }

    private nonisolated static func timestamp(fileSafe: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")   // 否则 12 小时制的设备会写成 "100742 PM"
        f.dateFormat = fileSafe ? "yyyyMMdd-HHmmss" : "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }
}
