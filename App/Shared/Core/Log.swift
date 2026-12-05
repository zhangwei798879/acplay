import Foundation
import os

/// 统一日志：写系统日志（devicectl --console / Console.app 可见），chiaki 内部日志也转到这里。
enum Log {
    static let core = Logger(subsystem: "anyplay", category: "core")
    static let chiaki = Logger(subsystem: "anyplay", category: "chiaki")
    /// 最近一次发现包发送失败的原文（chiaki 线程写，界面读）
    static let lastDiscoverySendError = OSAllocatedUnfairLock<String?>(initialState: nil)

    static func installChiakiForwarding() {
        ap_lib_init()
        ap_set_log_callback({ level, msg, _ in
            guard let msg else { return }
            let text = String(cString: msg)
            // 网段扫描时给不存在的地址发包必然失败（Host is down），每轮几百条，不记；只留最后一条供诊断
            if text.hasPrefix("Discovery failed to send") {
                Log.lastDiscoverySendError.withLock { $0 = text }
                return
            }
            #if DEBUG
            print("[chiaki \(level)] \(text)")   // devicectl --console 能看到
            #endif
            switch level {
            case 1: Log.chiaki.error("\(text, privacy: .public)")
            case 2: Log.chiaki.warning("\(text, privacy: .public)")
            default: Log.chiaki.info("\(text, privacy: .public)")
            }
        }, nil)
    }
}

#if DEBUG
/// 调试用：带时间戳打到标准输出（devicectl --console 可见）
func debugTrace(_ text: @autoclosure () -> String) {
    let t = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits).secondFraction(.fractional(3)))
    print("[app \(t)] \(text())")
}
#endif
