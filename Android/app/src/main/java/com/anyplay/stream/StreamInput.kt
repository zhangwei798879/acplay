package com.anyplay.stream

import android.os.Handler
import android.os.Looper
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import com.anyplay.chiaki.ControllerState

/**
 * 手柄按键 / 摇杆 → chiaki 手柄状态。按键映射来自上游安卓版 StreamInput（实测可用）。
 * 和苹果版 ControllerInput 一致：Share + Options 同按 = PS 键（很多系统会把手柄 PS 键拿去回桌面），
 * 按住 1 秒 = 呼出串流菜单；组合期间这两个键不发给主机。
 */
class StreamInput(
    private val onState: (ControllerState) -> Unit,
    private val onMenuRequested: () -> Unit,
) {
    private companion object {
        const val COMBO_HOLD_MS = 1000L
        const val PS_PULSE_MS = 100L
        /** 两个键不可能完全同时按下：单独按下 Share / Options 先扣住这么久，等另一个键 */
        const val COMBO_WINDOW_MS = 150L
        const val TAP_MS = 80L
    }

    private val keys = ControllerState()     // 按键
    private val motion = ControllerState()   // 摇杆、扳机、十字键（手柄报成轴）
    private var psPulse = false
    private val handler = Handler(Looper.getMainLooper())

    private var shareDown = false
    private var optionsDown = false
    private var comboActive = false
    private var comboLongFired = false
    private val comboLong = Runnable { comboLongFired = true; onMenuRequested() }
    /** 扣住还没发给主机的 Share / Options（11-12 店里：先按下的 Options 漏给主机，弹出了主机的选项栏） */
    private var pendingMask: UInt = 0U
    private val flushPending = Runnable {
        if (pendingMask != 0U && !comboActive) { keys.buttons = keys.buttons or pendingMask; pendingMask = 0U; send() }
    }

    /** 菜单打开时为 true：不再把手柄状态发给主机（先发一次全部松开） */
    var paused = false
        set(value) {
            if (field == value) return
            field = value
            if (value) onState(ControllerState())
        }

    fun isGamepad(event: KeyEvent): Boolean =
        event.source and InputDevice.SOURCE_GAMEPAD == InputDevice.SOURCE_GAMEPAD ||
            event.source and InputDevice.SOURCE_JOYSTICK == InputDevice.SOURCE_JOYSTICK

    /** 返回 true 表示已处理 */
    fun onKey(event: KeyEvent): Boolean {
        if (event.action != KeyEvent.ACTION_DOWN && event.action != KeyEvent.ACTION_UP) return false
        val down = event.action == KeyEvent.ACTION_DOWN
        if (event.repeatCount > 0) return true

        when (event.keyCode) {
            KeyEvent.KEYCODE_BUTTON_SELECT -> { shareDown = down; return shareOrOptions(ControllerState.BUTTON_SHARE, down) }
            KeyEvent.KEYCODE_BUTTON_START -> { optionsDown = down; return shareOrOptions(ControllerState.BUTTON_OPTIONS, down) }
            KeyEvent.KEYCODE_BUTTON_L2 -> { keys.l2State = if (down) UByte.MAX_VALUE else 0U; send(); return true }
            KeyEvent.KEYCODE_BUTTON_R2 -> { keys.r2State = if (down) UByte.MAX_VALUE else 0U; send(); return true }
        }
        val mask: UInt = when (event.keyCode) {
            KeyEvent.KEYCODE_BUTTON_A -> ControllerState.BUTTON_CROSS
            KeyEvent.KEYCODE_BUTTON_B -> ControllerState.BUTTON_MOON
            KeyEvent.KEYCODE_BUTTON_X -> ControllerState.BUTTON_BOX
            KeyEvent.KEYCODE_BUTTON_Y -> ControllerState.BUTTON_PYRAMID
            KeyEvent.KEYCODE_BUTTON_L1 -> ControllerState.BUTTON_L1
            KeyEvent.KEYCODE_BUTTON_R1 -> ControllerState.BUTTON_R1
            KeyEvent.KEYCODE_BUTTON_THUMBL -> ControllerState.BUTTON_L3
            KeyEvent.KEYCODE_BUTTON_THUMBR -> ControllerState.BUTTON_R3
            KeyEvent.KEYCODE_BUTTON_MODE, KeyEvent.KEYCODE_BUTTON_C -> ControllerState.BUTTON_PS
            // 有的手柄十字键报成按键而不是轴
            KeyEvent.KEYCODE_DPAD_UP -> ControllerState.BUTTON_DPAD_UP
            KeyEvent.KEYCODE_DPAD_DOWN -> ControllerState.BUTTON_DPAD_DOWN
            KeyEvent.KEYCODE_DPAD_LEFT -> ControllerState.BUTTON_DPAD_LEFT
            KeyEvent.KEYCODE_DPAD_RIGHT -> ControllerState.BUTTON_DPAD_RIGHT
            else -> return false
        }
        keys.buttons = if (down) keys.buttons or mask else keys.buttons and mask.inv()
        send()
        return true
    }

    /** Share / Options：先判断是不是组合键，不是才发给主机 */
    private fun shareOrOptions(mask: UInt, down: Boolean): Boolean {
        if (updateCombo()) return true
        if (down) {
            pendingMask = pendingMask or mask
            handler.removeCallbacks(flushPending)
            handler.postDelayed(flushPending, COMBO_WINDOW_MS)
        } else if (pendingMask and mask != 0U) {
            // 还没发出去就松开了：补一次短按
            pendingMask = pendingMask and mask.inv()
            keys.buttons = keys.buttons or mask
            send()
            handler.postDelayed({ keys.buttons = keys.buttons and mask.inv(); send() }, TAP_MS)
        } else {
            keys.buttons = keys.buttons and mask.inv()
            send()
        }
        return true
    }

    /** Share+Options 组合：返回 true 表示这次按键被组合吃掉了 */
    private fun updateCombo(): Boolean {
        if (shareDown && optionsDown && !comboActive) {
            comboActive = true
            comboLongFired = false
            // 扣住的键作废；万一已经发出去（按得很慢），先松开
            handler.removeCallbacks(flushPending)
            pendingMask = 0U
            keys.buttons = keys.buttons and (ControllerState.BUTTON_SHARE or ControllerState.BUTTON_OPTIONS).inv()
            send()
            handler.postDelayed(comboLong, COMBO_HOLD_MS)
            return true
        }
        if (comboActive) {
            if (!shareDown && !optionsDown) {
                comboActive = false
                handler.removeCallbacks(comboLong)
                if (!comboLongFired) pulsePs()
            } else if (!shareDown || !optionsDown) {
                handler.removeCallbacks(comboLong)
            }
            return true
        }
        return false
    }

    private fun pulsePs() {
        psPulse = true
        send()
        handler.postDelayed({ psPulse = false; send() }, PS_PULSE_MS)
    }

    fun onMotion(event: MotionEvent): Boolean {
        if (event.source and InputDevice.SOURCE_CLASS_JOYSTICK != InputDevice.SOURCE_CLASS_JOYSTICK) return false
        fun Float.signed() = (coerceIn(-1f, 1f) * Short.MAX_VALUE).toInt().toShort()
        fun Float.unsigned() = (coerceIn(0f, 1f) * 255f).toUInt().toUByte()
        motion.leftX = event.getAxisValue(MotionEvent.AXIS_X).signed()
        motion.leftY = event.getAxisValue(MotionEvent.AXIS_Y).signed()
        motion.rightX = event.getAxisValue(MotionEvent.AXIS_Z).signed()
        motion.rightY = event.getAxisValue(MotionEvent.AXIS_RZ).signed()
        motion.l2State = event.getAxisValue(MotionEvent.AXIS_LTRIGGER).unsigned()
        motion.r2State = event.getAxisValue(MotionEvent.AXIS_RTRIGGER).unsigned()
        val hatX = event.getAxisValue(MotionEvent.AXIS_HAT_X)
        val hatY = event.getAxisValue(MotionEvent.AXIS_HAT_Y)
        motion.buttons = (if (hatX > 0.5f) ControllerState.BUTTON_DPAD_RIGHT else 0U) or
            (if (hatX < -0.5f) ControllerState.BUTTON_DPAD_LEFT else 0U) or
            (if (hatY > 0.5f) ControllerState.BUTTON_DPAD_DOWN else 0U) or
            (if (hatY < -0.5f) ControllerState.BUTTON_DPAD_UP else 0U)
        send()
        return true
    }

    private var lastLog = 0L

    private fun send() {
        if (paused) return
        val state = keys or motion
        // 调试：每 0.5 秒最多打一条，确认手柄输入确实进到了 App（11-12 店里排查用）
        val now = android.os.SystemClock.uptimeMillis()
        if (com.anyplay.BuildConfig.DEBUG && now - lastLog > 500) {
            lastLog = now
            android.util.Log.d("StreamInput", "buttons=${state.buttons} L=(${state.leftX},${state.leftY}) R=(${state.rightX},${state.rightY}) l2=${state.l2State} r2=${state.r2State}")
        }
        // 有的手柄扳机既报按键又报轴，轴的数值更细，优先用轴
        if (motion.l2State > 0U) state.l2State = motion.l2State
        if (motion.r2State > 0U) state.r2State = motion.r2State
        if (psPulse) state.buttons = state.buttons or ControllerState.BUTTON_PS
        onState(state)
    }
}
