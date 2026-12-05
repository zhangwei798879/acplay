import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AVFAudio) && !os(macOS)
import AVFAudio
#endif

/// 各平台差异集中在这里，其余代码不写 #if
enum Platform {
    #if os(macOS)
    private static var displayActivity: NSObjectProtocol?
    #endif

    /// 串流时不让屏幕休眠
    static func keepAwake(_ on: Bool) {
        #if os(macOS)
        if on, displayActivity == nil {
            displayActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated], reason: "串流中")
        } else if !on, let activity = displayActivity {
            ProcessInfo.processInfo.endActivity(activity)
            displayActivity = nil
        }
        #else
        UIApplication.shared.isIdleTimerDisabled = on
        #endif
    }

    /// iOS/tvOS 需要声明音频用途；macOS 没有音频会话
    static func activatePlaybackAudio() throws {
        #if !os(macOS)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    /// tvOS 的手柄 PS 键归系统（用 Share+Options 代替）；iOS/macOS 可以直接用
    static var homeButtonReservedBySystem: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }
}
