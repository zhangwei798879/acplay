import CoreHaptics
import QuartzCore
import GameController

/// 把手柄状态转成 chiaki 的手柄状态，主机震动反馈转给手柄马达。
/// Siri 遥控器只用来呼出/关闭串流菜单（说明书第 5 节：遥控器不当手柄用）。
/// tvOS 不把手柄 Home 键交给 App（https://developer.apple.com/forums/thread/715012），
/// 所以用 Share+Options 同按代替 PS 键：短按 = PS 键，按住 1 秒 = 串流菜单。
/// iOS/macOS 上 PS 键本身也这样处理（说明书第 5 节"长按 PS 键 1 秒呼出"）。
final class ControllerInput {
    var onState: ((APControllerState) -> Void)?
    var onRemoteMenu: (() -> Void)?
    /// 按住 Share+Options 1 秒；串流菜单属于阶段 2，目前只记日志
    var onMenuRequested: (() -> Void)?
    /// 菜单打开时为 true：不再把手柄状态发给主机（先发一次全部松开）
    var paused = false {
        didSet {
            guard paused != oldValue, paused else { return }
            var idle = APControllerState()
            idle.orient_w = 1
            onState?(idle)
        }
    }

    private static let comboHoldSeconds = 1.0
    private static let psPulseSeconds = 0.1
    /// 组合键从两键同按开始，到两键都松开结束；期间不把 Share/Options 发给主机
    private var comboActive = false
    private var comboID = 0
    private var comboLongFired = false
    private var psPulse = false

    private var gamepad: GCController?
    private var hapticEngine: CHHapticEngine?
    // 只用普通播放器：手柄上 makeAdvancedPlayer 会让触觉服务断开、引擎以系统错误停止
    // （https://developer.apple.com/forums/thread/773615），"测试手柄震动" 用普通播放器一直正常
    private var hapticPlayer: CHHapticPatternPlayer?
    private var hapticsStreaming = false          // 当前播放器是触觉音频换算的连续震动
    private var hapticsWatchdog: DispatchWorkItem?
    private var lastEngineRebuild = 0.0
    private var observers: [NSObjectProtocol] = []

    func start() {
        GCController.shouldMonitorBackgroundEvents = false
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.rebind()
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.rebind()
        })
        rebind()
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        comboActive = false
        psPulse = false
        stopRumble()
        hapticEngine?.stop()
        hapticEngine = nil
        for controller in GCController.controllers() {
            controller.extendedGamepad?.valueChangedHandler = nil
            controller.microGamepad?.buttonMenu.pressedChangedHandler = nil
        }
        gamepad = nil   // 否则再次 start() 时 rebind 认为没变，不会重新挂回调
    }

    var controllerName: String? { gamepad?.vendorName }
    /// 调试用：收到主机震动事件的次数、手柄马达是否可用
    private(set) var rumbleEvents = 0
    /// 调试用：收到的最大震动强度 0–255（只收到 0 说明主机只发了"停止震动"）
    private(set) var rumbleMax: UInt8 = 0
    /// 调试用：最近一次震动出错的原因（引擎被系统停掉、播放失败等）
    private(set) var hapticsError: String?
    var hapticsAvailable: Bool { hapticEngine != nil }

    private func rebind() {
        for controller in GCController.controllers() {
            if controller.extendedGamepad == nil, let micro = controller.microGamepad {
                // Siri 遥控器：菜单键呼出或关闭串流菜单
                micro.buttonMenu.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { self?.onRemoteMenu?() }
                }
            }
        }

        let pads = GCController.controllers().filter { $0.extendedGamepad != nil }
        guard let controller = pads.first(where: { $0.extendedGamepad is GCDualShockGamepad || $0.extendedGamepad is GCDualSenseGamepad }) ?? pads.first,
              let pad = controller.extendedGamepad else {
            gamepad = nil
            return
        }
        if controller === gamepad { return }
        gamepad = controller
        Log.core.info("controller bound: \(controller.vendorName ?? "?", privacy: .public)")

        // PS 键、Options、Share 默认会被系统手势占用，串流时交给游戏
        pad.buttonHome?.preferredSystemGestureState = .disabled
        pad.buttonMenu.preferredSystemGestureState = .disabled
        pad.buttonOptions?.preferredSystemGestureState = .disabled

        pad.valueChangedHandler = { [weak self] pad, element in
            #if DEBUG
            if let button = element as? GCControllerButtonInput, button.isPressed {
                debugTrace("pad press \(button.localizedName ?? "?")")
            }
            #endif
            self?.send(pad)
        }
        setupHaptics(controller)
        send(pad)
    }

    private func send(_ pad: GCExtendedGamepad) {
        guard !paused else { return }
        var s = APControllerState()
        var b: UInt32 = 0
        func set(_ pressed: Bool, _ bit: UInt32) { if pressed { b |= bit } }
        set(pad.buttonA.isPressed, 1 << 0)            // ✕
        set(pad.buttonB.isPressed, 1 << 1)            // ○
        set(pad.buttonX.isPressed, 1 << 2)            // □
        set(pad.buttonY.isPressed, 1 << 3)            // △
        set(pad.dpad.left.isPressed, 1 << 4)
        set(pad.dpad.right.isPressed, 1 << 5)
        set(pad.dpad.up.isPressed, 1 << 6)
        set(pad.dpad.down.isPressed, 1 << 7)
        set(pad.leftShoulder.isPressed, 1 << 8)
        set(pad.rightShoulder.isPressed, 1 << 9)
        set(pad.leftThumbstickButton?.isPressed ?? false, 1 << 10)
        set(pad.rightThumbstickButton?.isPressed ?? false, 1 << 11)
        let options = pad.buttonMenu.isPressed
        let share = pad.buttonOptions?.isPressed ?? false
        let home = pad.buttonHome?.isPressed ?? false     // tvOS 上收不到
        updateCombo(pad, trigger: (share && options) || home, released: !share && !options && !home)
        if !comboActive {
            set(options, 1 << 12)                     // OPTIONS
            set(share, 1 << 13)                       // SHARE / CREATE
        }
        set(psPulse, 1 << 15)                         // PS 只以脉冲发出

        if let ds4 = pad as? GCDualShockGamepad {
            set(ds4.touchpadButton.isPressed, 1 << 14)
            applyTouch(ds4.touchpadPrimary, into: &s)
        } else if let ds = pad as? GCDualSenseGamepad {
            set(ds.touchpadButton.isPressed, 1 << 14)
            applyTouch(ds.touchpadPrimary, into: &s)
        }
        s.buttons = b
        s.l2 = UInt8(clamping: Int(pad.leftTrigger.value * 255))
        s.r2 = UInt8(clamping: Int(pad.rightTrigger.value * 255))
        // GameController 的 Y 轴向上为正，主机端向下为正
        s.left_x = Self.axis(pad.leftThumbstick.xAxis.value)
        s.left_y = Self.axis(-pad.leftThumbstick.yAxis.value)
        s.right_x = Self.axis(pad.rightThumbstick.xAxis.value)
        s.right_y = Self.axis(-pad.rightThumbstick.yAxis.value)
        s.orient_w = 1
        onState?(s)
    }

    /// trigger：Share+Options 同按，或 PS 键按下；released：相关键全部松开
    private func updateCombo(_ pad: GCExtendedGamepad, trigger: Bool, released: Bool) {
        if !comboActive {
            guard trigger else { return }
            comboActive = true
            comboLongFired = false
            comboID += 1
            let id = comboID
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.comboHoldSeconds) { [weak self] in
                guard let self, self.comboActive, self.comboID == id else { return }
                self.comboLongFired = true
                Log.core.info("combo hold: menu requested")
                self.onMenuRequested?()
            }
        } else if released {
            comboActive = false
            if !comboLongFired { pulsePS(pad) }
        }
    }

    /// 按下 PS 键一小段时间再松开
    private func pulsePS(_ pad: GCExtendedGamepad) {
        psPulse = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.psPulseSeconds) { [weak self, weak pad] in
            guard let self else { return }
            self.psPulse = false
            if let pad { self.send(pad) }
        }
    }

    private func applyTouch(_ touch: GCControllerDirectionPad, into s: inout APControllerState) {
        let x = touch.xAxis.value, y = touch.yAxis.value
        // 手指离开时系统报 (0,0)；触摸板正中心恰好为 0 的情况可忽略
        guard x != 0 || y != 0 else { return }
        s.touch_down = true
        s.touch_x = UInt16(clamping: Int((x + 1) / 2 * 1919))
        s.touch_y = UInt16(clamping: Int((1 - (y + 1) / 2) * 941))
    }

    private static func axis(_ v: Float) -> Int16 {
        Int16(clamping: Int((max(-1, min(1, v)) * 32767).rounded()))
    }

    // MARK: 震动

    private func setupHaptics(_ controller: GCController) {
        let old = hapticEngine
        hapticEngine = nil
        old?.stop()
        let engine = controller.haptics?.createEngine(withLocality: .default)
        hapticEngine = engine
        // 系统可能在串流途中停掉或重置引擎，记下原因，下次震动时重建（只认当前这个引擎的回调）
        engine?.stoppedHandler = { [weak self, weak engine] reason in
            Log.core.error("haptics engine stopped: \(reason.rawValue)")
            DispatchQueue.main.async {
                guard let self, let engine, self.hapticEngine === engine else { return }
                self.hapticsError = String(localized: "引擎被停止(\(reason.rawValue))")
            }
        }
        engine?.resetHandler = { [weak self, weak engine] in
            Log.core.error("haptics engine reset")
            DispatchQueue.main.async {
                guard let self, let engine, self.hapticEngine === engine else { return }
                self.hapticsError = String(localized: "引擎被重置")
            }
        }
        do {
            try hapticEngine?.start()
        } catch {
            Log.core.error("haptics start failed: \(error.localizedDescription, privacy: .public)")
            hapticEngine = nil
        }
        if hapticEngine == nil { Log.core.info("controller has no haptics") }
    }

    /// 引擎被系统停止 / 重置 / 播放失败后，原引擎重新 start 也会报错（例如 App 进过后台后 CoreHaptics -4810），
    /// 所以直接按当前手柄新建一个；最多每秒重建一次
    private func readyEngine() -> CHHapticEngine? {
        guard hapticsError != nil || hapticEngine == nil else { return hapticEngine }
        let now = CACurrentMediaTime()
        guard now - lastEngineRebuild > 1, let gamepad else { return nil }
        lastEngineRebuild = now
        stopRumble()
        Log.core.info("rebuilding haptics engine")
        setupHaptics(gamepad)
        if hapticEngine != nil { hapticsError = nil }
        return hapticEngine
    }

    /// left 低频大马达、right 高频小马达，0–255
    func rumble(left: UInt8, right: UInt8) {
        rumbleEvents += 1
        rumbleMax = max(rumbleMax, left, right)
        Log.core.debug("rumble \(left) \(right)")
        let strength = Float(max(left, right)) / 255
        stopRumble()
        guard strength > 0, let engine = readyEngine() else { return }
        let sharpness: Float = right > left ? 0.8 : 0.2
        do {
            let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: strength),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ], relativeTime: 0, duration: 30)
            let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
            hapticPlayer = player
        } catch {
            Log.core.error("rumble failed: \(error.localizedDescription, privacy: .public)")
            hapticsError = String(localized: "播放失败：\(error.localizedDescription)")
        }
    }

    /// PS5 触觉音频换算出的震动，约每 30 ms 来一次：沿用同一个播放器只改强度；0.3 秒没有新数据就停
    func haptics(left: UInt8, right: UInt8) {
        rumbleEvents += 1
        rumbleMax = max(rumbleMax, left, right)
        hapticsWatchdog?.cancel()
        let strength = Float(max(left, right)) / 255
        guard strength > 0 else { stopRumble(); return }
        guard let engine = readyEngine() else { return }
        do {
            if hapticsStreaming, let player = hapticPlayer {
                try player.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: strength, relativeTime: 0)],
                                          atTime: CHHapticTimeImmediate)
            } else {
                stopRumble()
                let sharpness: Float = right > left ? 0.8 : 0.2
                let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                ], relativeTime: 0, duration: 30)
                let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: [
                    CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: strength, relativeTime: 0),
                ]))
                try player.start(atTime: CHHapticTimeImmediate)
                hapticPlayer = player
                hapticsStreaming = true
            }
        } catch {
            Log.core.error("haptics failed: \(error.localizedDescription, privacy: .public)")
            hapticsError = String(localized: "播放失败：\(error.localizedDescription)")
            stopRumble()
            return
        }
        let watchdog = DispatchWorkItem { [weak self] in self?.stopRumble() }
        hapticsWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: watchdog)
    }

    /// 不连主机，直接让手柄震 0.5 秒，用来区分"手柄马达"和"主机信号"两段问题
    static func testVibration(completion: @escaping (String) -> Void) {
        guard let controller = GCController.controllers().first(where: { $0.extendedGamepad != nil }) else {
            completion(String(localized: "没有连接手柄")); return
        }
        guard let engine = controller.haptics?.createEngine(withLocality: .default) else {
            completion(String(localized: "\(controller.vendorName ?? String(localized: "手柄")) 不支持震动")); return
        }
        do {
            try engine.start()
            let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            ], relativeTime: 0, duration: 0.5)
            let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                withExtendedLifetime(player) {}
                engine.stop()
                completion(String(localized: "已发出 0.5 秒震动，请确认手柄是否震了"))
            }
        } catch {
            Log.core.error("test vibration failed: \(error.localizedDescription, privacy: .public)")
            completion(String(localized: "震动失败：\(error.localizedDescription)"))
        }
    }

    private func stopRumble() {
        try? hapticPlayer?.stop(atTime: CHHapticTimeImmediate)
        hapticPlayer = nil
        hapticsStreaming = false
    }
}
