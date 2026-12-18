import Foundation

/// 请用户评分（11-20，上架对话定；12-14 改为按版本最多请求一次）：第 3 次"成功串流"结束后请求一次，每个版本最多一次。
/// 成功 = 正常结束（不是出错断开）且出画面后至少 2 分钟，连不上、秒退都不算。
/// 是否真的弹窗由系统决定（一年最多 3 次等限制）；tvOS 没有评分弹窗，计数照记但不请求
enum ReviewPrompt {
    static let threshold = 3
    static let minDuration: TimeInterval = 120
    private static let countKey = "review.successfulStreams"
    private static let askedVersionKey = "review.requestedVersion"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// 记一次串流结束；返回 true 表示现在该请求评分（同时记下当前版本号，该版本不再请求）
    static func recordEnd(
        streamedFor duration: TimeInterval?,
        isError: Bool,
        defaults: UserDefaults = .standard,
        version: String = currentVersion
    ) -> Bool {
        guard !isError,
              let duration, duration >= minDuration,
              defaults.string(forKey: askedVersionKey) != version
        else { return false }
        let count = defaults.integer(forKey: countKey) + 1
        defaults.set(count, forKey: countKey)
        guard count >= threshold else { return false }
        defaults.set(version, forKey: askedVersionKey)
        return true
    }

    /// 串流页记下"该请求了"，回到首页后由首页弹（串流页消失时弹会被一起收走）
    @MainActor static var pending = false
}
