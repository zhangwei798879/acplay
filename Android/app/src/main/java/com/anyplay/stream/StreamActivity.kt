package com.anyplay.stream

import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.os.CombinedVibration
import android.util.Log
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.anyplay.R
import com.anyplay.chiaki.ConnectInfo
import com.anyplay.chiaki.ConnectedEvent
import com.anyplay.chiaki.CreateError
import com.anyplay.chiaki.Event
import com.anyplay.chiaki.LoginPinRequestEvent
import com.anyplay.chiaki.QuitEvent
import com.anyplay.chiaki.RumbleEvent
import com.anyplay.chiaki.Session
import com.anyplay.core.StreamPrefs
import com.anyplay.ui.AcColors
import com.anyplay.ui.AcplayTheme
import com.anyplay.ui.LogoMark
import com.anyplay.ui.glassPanel
import kotlin.math.max

/**
 * 串流页：全屏画面（MediaCodec 直接画到 SurfaceView）+ 一层 Compose 提示 / 菜单。
 * 手柄：Share+Options 短按 = PS 键，按住 1 秒 = 菜单；遥控器 / 手机返回键 = 菜单。
 * 震动：连着手柄就转给手柄马达，没连手柄才震手机（上游一律震手机，11-12 店里发现）。
 */
class StreamActivity : ComponentActivity() {
    companion object {
        private const val TAG = "Stream"
        private const val EXTRA_CONNECT = "connect"
        private const val EXTRA_NAME = "name"
        private const val EXTRA_JUST_WOKE = "justWoke"
        private const val EXTRA_TUNNEL = "viaTunnel"
        /** "正在使用"时最多等几次（每次约 2 秒 + 握手），以及距离上次断开 / 唤醒多久内才等 */
        private const val MAX_RELEASE_WAITS = 8
        private const val RELEASE_WINDOW_MS = 30_000L

        /** justWoke：刚由我们唤醒。PS4 刚醒来时会先回"正在使用"，几秒后才接受串流（店里 2 号机实测） */
        /** viaTunnel：人在外面、网关 HTTP 连不上（首页决定），经打洞的隧道串流（V0，苹果版 StreamSession.viaTunnel） */
        fun intent(context: Context, info: ConnectInfo, name: String, justWoke: Boolean = false, viaTunnel: Boolean = false) =
            Intent(context, StreamActivity::class.java).putExtra(EXTRA_CONNECT, info).putExtra(EXTRA_NAME, name)
                .putExtra(EXTRA_JUST_WOKE, justWoke).putExtra(EXTRA_TUNNEL, viaTunnel)
    }

    private sealed interface Phase {
        data object Connecting : Phase
        data object Playing : Phase
        data class Ended(val message: Int, val detail: String?) : Phase
    }

    private var phase by mutableStateOf<Phase>(Phase.Connecting)
    private var menuOpen by mutableStateOf(false)
    private var menuIndex by mutableIntStateOf(0)
    private var autoRetries = 0
    /** 我们自己上一次断开（或唤醒）的时间：刚断开就重连（切画质）、刚唤醒时主机还没准备好，会回"正在使用" */
    private var lastStopAt = 0L
    private var releaseWaits = 0
    /** 画面下方的一句提示（操作说明 / 不支持震动），几秒后自动消失 */
    private var tip by mutableStateOf<Int?>(null)
    private var vibrationNoticeShown = false
    private val hideTip = Runnable { tip = null }

    private lateinit var info: ConnectInfo
    private var session: Session? = null
    private var surfaceView: SurfaceView? = null
    private var aspectFrame: AspectFrame? = null
    private var fill by mutableStateOf(false)
    private var showStats by mutableStateOf(true)
    private var sleepOnExit by mutableStateOf(false)
    /** 状态条文字，每秒刷新一次 */
    private var statsText by mutableStateOf("")
    /** 打洞隧道句柄（0 = 不走隧道） */
    private var tunnel = 0L
    private var viaTunnel = false
    private var repunching = false
    private var lastRepunch = 0L

    private val statsTick = object : Runnable {
        override fun run() {
            updateStats()
            checkTunnel()
            window.decorView.postDelayed(this, 1000)
        }
    }
    private val input = StreamInput(onState = { session?.setControllerState(it) }, onMenuRequested = { openMenu() })

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        info = intent.getParcelableExtra(EXTRA_CONNECT) ?: return finish()
        val name = intent.getStringExtra(EXTRA_NAME) ?: ""
        // 刚唤醒的主机和刚断开的一样，先按"还没准备好"处理
        if (intent.getBooleanExtra(EXTRA_JUST_WOKE, false)) lastStopAt = android.os.SystemClock.elapsedRealtime()
        viaTunnel = intent.getBooleanExtra(EXTRA_TUNNEL, false)

        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        // 挖孔/刘海屏：横屏时画面也用上挖孔那一侧（"铺满屏幕"时左边不再留一条黑边，华为实测）
        if (android.os.Build.VERSION.SDK_INT >= 28) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        WindowInsetsControllerCompat(window, window.decorView).apply {
            hide(WindowInsetsCompat.Type.systemBars())
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        }

        val surface = SurfaceView(this)
        surfaceView = surface
        fill = StreamPrefs.fill(this)
        showStats = StreamPrefs.showStats(this)
        sleepOnExit = StreamPrefs.sleepOnExit(this)
        val frame = AspectFrame(this).apply { fill = this@StreamActivity.fill; addView(surface) }
        aspectFrame = frame
        val overlay = ComposeView(this).apply { setContent { AcplayTheme { Overlay(name) } } }
        setContentView(FrameLayout(this).apply {
            setBackgroundColor(android.graphics.Color.BLACK)
            addView(frame, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            addView(overlay, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        })

        surface.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {}
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) { session?.setSurface(holder.surface) }
            override fun surfaceDestroyed(holder: SurfaceHolder) { session?.setSurface(null) }
        })

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() { if (menuOpen) closeMenu() else openMenu() }
        })

        start()
        window.decorView.post(statsTick)
    }

    override fun onDestroy() {
        window.decorView.removeCallbacks(statsTick)
        val t = tunnel
        tunnel = 0
        // 等 chiaki 线程结束后再关隧道（stop() 在后台线程 dispose）
        if (t != 0L) Thread { Thread.sleep(1500); com.anyplay.core.Punch.close(t) }.start()
        super.onDestroy()
    }

    /** 4 秒收不到网关任何包 → 换网络 / NAT 过期：新端口重查 STUN → MQTT → 低 TTL，会话不变 */
    private fun checkTunnel() {
        val t = tunnel
        if (t == 0L || repunching) return
        val now = android.os.SystemClock.elapsedRealtime()
        if (com.anyplay.core.TunnelNative.idleMs(t) < 4000 || now - lastRepunch < 3000) return
        val token = com.anyplay.core.GatewayConfig.load(this)?.token ?: return
        repunching = true
        lastRepunch = now
        lifecycleScope.launch(kotlinx.coroutines.Dispatchers.IO) {
            val ok = com.anyplay.core.Punch.repunch(token, t)
            Log.i(TAG, "repunch ${if (ok) "ok" else "failed"}")
            repunching = false
        }
    }

    private fun updateStats() {
        val s = session
        if (!showStats || s == null || phase != Phase.Playing) { statsText = ""; return }
        val v = try { s.stats() } catch (e: Throwable) { return }
        val loss = v[2] * 100
        statsText = getString(R.string.stream_stats, info.videoProfile.height, info.videoProfile.maxFPS,
            v[1].toInt(), String.format(java.util.Locale.US, "%.1f", v[0]), String.format(java.util.Locale.US, "%.1f", loss))
    }

    private fun start() {
        phase = Phase.Connecting
        // 人在外面：先经打洞建隧道，chiaki 改连 127.0.0.1（苹果版 StreamSession 同）
        if (viaTunnel && tunnel == 0L) {
            val token = com.anyplay.core.GatewayConfig.load(this)?.token
            if (token == null) { phase = Phase.Ended(R.string.stream_direct_failed, null); return }
            lifecycleScope.launch {
                val h = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { com.anyplay.core.Punch.open(token, info.host) }
                if (isFinishing) { h?.let { com.anyplay.core.Punch.close(it) }; return@launch }
                if (h == null) { phase = Phase.Ended(R.string.stream_direct_failed, null); return@launch }
                tunnel = h
                start()
            }
            return
        }
        try {
            val connect = if (tunnel != 0L) info.copy(host = "127.0.0.1") else info
            val s = Session(connect, null, false)
            s.eventCallback = { event -> runOnUiThread { onEvent(event) } }
            s.start()
            surfaceView?.holder?.surface?.takeIf { it.isValid }?.let { s.setSurface(it) }
            session = s
        } catch (e: CreateError) {
            Log.e(TAG, "session create failed: $e")
            phase = Phase.Ended(R.string.stream_failed, e.errorCode.toString())
        }
    }

    private fun stop(sleep: Boolean = false) {
        val s = session ?: return
        session = null
        lastStopAt = android.os.SystemClock.elapsedRealtime()
        stopRumble()
        if (sleep) {
            // 先发休眠指令，稍等再断开，主机才收得到（苹果版同样先 goto_bed 再 stop）
            s.gotoBed()
            Thread { Thread.sleep(500); s.stop(); s.dispose() }.start()
            return
        }
        s.stop()
        // dispose 会等 chiaki 的线程结束，不放在主线程
        Thread { s.dispose() }.start()
    }

    private fun onEvent(event: Event) {
        when (event) {
            is ConnectedEvent -> { phase = Phase.Playing; autoRetries = 0; releaseWaits = 0; showTip(R.string.stream_tip, 8000) }
            is QuitEvent -> {
                stop()
                // 刚配对完主机还停在"登录设备"页时会拒绝连接，几秒后就好：开始阶段的失败自动重试两次，不让用户去点重试
                // 主机正被别的设备串流：重试没用，直接说清楚（苹果版同样提示）。4 = CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_IN_USE
                if (event.reason.value == 4) {
                    // 刚自己断开过（切画质 / 重试）：是主机还没释放上一次连接，等一等再连（苹果版 waitingForRelease 同理，华为实测）
                    // 刚唤醒（2 号机实测）同理
                    if (android.os.SystemClock.elapsedRealtime() - lastStopAt < RELEASE_WINDOW_MS && releaseWaits < MAX_RELEASE_WAITS) {
                        releaseWaits++
                        phase = Phase.Connecting
                        window.decorView.postDelayed({ if (!isFinishing) start() }, 2000)
                        return
                    }
                    phase = Phase.Ended(R.string.stream_in_use, null)
                    return
                }
                if (event.reason.isError && phase == Phase.Connecting && autoRetries < 2) {
                    autoRetries++
                    window.decorView.postDelayed({ if (!isFinishing) start() }, 2500)
                    return
                }
                phase = if (event.reason.isError) Phase.Ended(R.string.stream_disconnected, event.reasonString ?: event.reason.toString())
                else Phase.Ended(R.string.stream_ended, null)
            }
            is LoginPinRequestEvent -> {
                // 主机设了"登录密码"时才会要；目前不支持，说人话后退出
                stop()
                phase = Phase.Ended(R.string.stream_login_pin, null)
            }
            is RumbleEvent -> rumble(event.left.toInt(), event.right.toInt())
        }
    }

    private fun showTip(res: Int, ms: Long) {
        tip = res
        window.decorView.removeCallbacks(hideTip)
        window.decorView.postDelayed(hideTip, ms)
    }

    // ---- 菜单 ----

    private fun openMenu() {
        if (phase != Phase.Playing) return
        menuIndex = 0
        menuOpen = true
        input.paused = true
    }

    private fun closeMenu() {
        menuOpen = false
        input.paused = false
    }

    /** 串流菜单的项目，顺序就是菜单显示顺序 */
    private enum class MenuItem { RESUME, QUALITY, FILL, STATS, SLEEP, DISCONNECT }

    private fun menuActivate(index: Int) {
        when (MenuItem.entries[index]) {
            MenuItem.RESUME -> closeMenu()
            MenuItem.QUALITY -> {
                // 切换画质：记住设置，用新画质重新连接
                val next = if (info.videoProfile.height >= 1080) 720 else 1080
                StreamPrefs.setHeight(this, next)
                closeMenu()
                stop()
                info = info.copy(videoProfile = StreamPrefs.profile(next))
                autoRetries = 0
                window.decorView.postDelayed({ if (!isFinishing) start() }, 2500)  // 主机释放上一个连接要几秒，800 ms 时会先回"正在使用"
            }
            MenuItem.FILL -> {
                fill = !fill
                StreamPrefs.setFill(this, fill)
                aspectFrame?.apply { this.fill = this@StreamActivity.fill; requestLayout() }
            }
            MenuItem.STATS -> {
                showStats = !showStats
                StreamPrefs.setShowStats(this, showStats)
                updateStats()
            }
            MenuItem.SLEEP -> {
                sleepOnExit = !sleepOnExit
                StreamPrefs.setSleepOnExit(this, sleepOnExit)
            }
            MenuItem.DISCONNECT -> { stop(sleepOnExit); finish() }
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val ended = phase is Phase.Ended
        if (menuOpen || ended) {
            // 菜单 / 结束页：十字键选、确认键或 ✕ 键按下、○ 或返回键关闭
            if (event.action != KeyEvent.ACTION_DOWN) return true.takeIf { input.isGamepad(event) } ?: super.dispatchKeyEvent(event)
            val count = if (ended) 2 else MenuItem.entries.size  // 结束页：重试 / 返回
            // 串流菜单两列（手机横屏一列放不下 6 项，华为实测），上下跳一行；结束页一列
            val row = if (ended) 1 else MENU_COLUMNS
            when (event.keyCode) {
                KeyEvent.KEYCODE_DPAD_UP -> { menuIndex = (menuIndex + count - row) % count; return true }
                KeyEvent.KEYCODE_DPAD_DOWN -> { menuIndex = (menuIndex + row) % count; return true }
                KeyEvent.KEYCODE_DPAD_LEFT -> { menuIndex = (menuIndex + count - 1) % count; return true }
                KeyEvent.KEYCODE_DPAD_RIGHT -> { menuIndex = (menuIndex + 1) % count; return true }
                KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                    if (ended) endedActivate(menuIndex) else menuActivate(menuIndex); return true
                }
                KeyEvent.KEYCODE_BUTTON_B, KeyEvent.KEYCODE_BACK -> {
                    if (ended) finish() else closeMenu(); return true
                }
            }
            return super.dispatchKeyEvent(event)
        }
        if (com.anyplay.BuildConfig.DEBUG) Log.d(TAG, "key ${KeyEvent.keyCodeToString(event.keyCode)} action=${event.action} source=0x${Integer.toHexString(event.source)} device=${event.device?.name}")
        if (input.isGamepad(event) && input.onKey(event)) return true
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        if (!menuOpen && input.onMotion(event)) return true
        return super.dispatchGenericMotionEvent(event)
    }

    private fun endedActivate(index: Int) {
        if (index == 0) { menuIndex = 0; start() } else finish()
    }

    // ---- 震动 ----

    private fun gamepads(): List<InputDevice> = InputDevice.getDeviceIds().toList().mapNotNull { InputDevice.getDevice(it) }
        .filter { it.sources and InputDevice.SOURCE_GAMEPAD == InputDevice.SOURCE_GAMEPAD }

    private fun rumble(left: Int, right: Int) {
        if (left == 0 && right == 0) return stopRumble()
        var routed = false
        for (pad in gamepads()) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = pad.vibratorManager
                val ids = vm.vibratorIds
                if (ids.size >= 2) {
                    // 两个马达：左边大马达、右边小马达分开震
                    val combo = CombinedVibration.startParallel()
                    if (left > 0) combo.addVibrator(ids[0], VibrationEffect.createOneShot(1000, left.coerceIn(1, 255)))
                    if (right > 0) combo.addVibrator(ids[1], VibrationEffect.createOneShot(1000, right.coerceIn(1, 255)))
                    vm.vibrate(combo.combine()); routed = true; continue
                } else if (ids.size == 1) {
                    vm.defaultVibrator.vibrate(VibrationEffect.createOneShot(1000, max(left, right).coerceIn(1, 255))); routed = true; continue
                }
            }
            @Suppress("DEPRECATION")
            val v = pad.vibrator
            if (v.hasVibrator()) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) v.vibrate(VibrationEffect.createOneShot(1000, max(left, right).coerceIn(1, 255)))
                else @Suppress("DEPRECATION") v.vibrate(1000)
                routed = true
            }
        }
        if (routed) return
        if (gamepads().isNotEmpty()) {
            // 连了手柄但这台设备的系统不支持手柄震动（11-12 店里 NanoPC-T4 就是）：不去震盒子 / 手机，提示一次
            if (!vibrationNoticeShown) { vibrationNoticeShown = true; showTip(R.string.stream_no_vibration, 6000) }
            return
        }
        phoneVibrator()?.let { v ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) v.vibrate(VibrationEffect.createOneShot(1000, max(left, right).coerceIn(1, 255)))
            else @Suppress("DEPRECATION") v.vibrate(1000)
        }
    }

    private fun stopRumble() {
        for (pad in gamepads()) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) pad.vibratorManager.cancel()
            else @Suppress("DEPRECATION") pad.vibrator.cancel()
        }
        phoneVibrator()?.cancel()
    }

    private fun phoneVibrator(): Vibrator? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) (getSystemService(VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
        else @Suppress("DEPRECATION") (getSystemService(VIBRATOR_SERVICE) as Vibrator)

    override fun onStop() {
        super.onStop()
        // 切到后台就断开，不在后台占着主机
        if (!isChangingConfigurations) { stop(); finish() }
    }

    // ---- 界面 ----

    @Composable
    private fun Overlay(name: String) {
        if (phase == Phase.Playing && !menuOpen && statsText.isNotEmpty()) {
            Box(Modifier.fillMaxSize().padding(16.dp), contentAlignment = Alignment.TopEnd) {
                Text(statsText, color = Color.White.copy(alpha = 0.85f), fontSize = 12.sp,
                    modifier = Modifier.background(Color.Black.copy(alpha = 0.5f), RoundedCornerShape(10.dp)).padding(horizontal = 10.dp, vertical = 6.dp))
            }
        }
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            when (val p = phase) {
                Phase.Connecting -> Panel {
                    LogoMark(size = 72.dp)
                    Spacer(Modifier.height(16.dp))
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        CircularProgressIndicator(Modifier.size(20.dp), color = Color.White, strokeWidth = 2.dp)
                        Spacer(Modifier.width(12.dp))
                        Text(stringResource(R.string.stream_connecting, name), color = Color.White, fontSize = 18.sp)
                    }
                }
                is Phase.Ended -> Panel {
                    LogoMark(size = 56.dp)
                    Spacer(Modifier.height(14.dp))
                    Text(stringResource(p.message), color = Color.White, fontSize = 18.sp)
                    Spacer(Modifier.height(18.dp))
                    MenuButtons(listOf(stringResource(R.string.stream_retry), stringResource(R.string.stream_back))) { endedActivate(it) }
                }
                Phase.Playing -> if (!menuOpen) tip?.let { res ->
                    Box(Modifier.fillMaxSize().padding(bottom = 28.dp), contentAlignment = Alignment.BottomCenter) {
                        Text(
                            stringResource(res), color = Color.White, fontSize = 15.sp,
                            modifier = Modifier.background(Color.Black.copy(alpha = 0.55f), RoundedCornerShape(50))
                                .glassPanel(RoundedCornerShape(50)).padding(horizontal = 20.dp, vertical = 10.dp),
                        )
                    }
                } else Panel {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        LogoMark(size = 32.dp)
                        Spacer(Modifier.width(12.dp))
                        Text(stringResource(R.string.stream_menu), color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
                    }
                    Spacer(Modifier.height(12.dp))
                    val on = stringResource(R.string.stream_on)
                    val off = stringResource(R.string.stream_off)
                    MenuButtons(MenuItem.entries.map {
                        when (it) {
                            MenuItem.RESUME -> stringResource(R.string.stream_resume)
                            MenuItem.QUALITY -> stringResource(R.string.stream_quality, "${info.videoProfile.height}p")
                            MenuItem.FILL -> stringResource(R.string.stream_fill,
                                stringResource(if (fill) R.string.stream_fill_fill else R.string.stream_fill_fit))
                            MenuItem.STATS -> stringResource(R.string.stream_show_stats, if (showStats) on else off)
                            MenuItem.SLEEP -> stringResource(R.string.stream_sleep_on_exit, if (sleepOnExit) on else off)
                            MenuItem.DISCONNECT -> stringResource(R.string.stream_disconnect)
                        }
                    }, columns = MENU_COLUMNS) { menuActivate(it) }
                    Spacer(Modifier.height(10.dp))
                    Text(stringResource(R.string.stream_menu_hint), color = Color.White.copy(alpha = 0.55f), fontSize = 12.sp, lineHeight = 16.sp)
                }
            }
        }
    }

    @Composable
    private fun Panel(content: @Composable () -> Unit) {
        Column(
            Modifier.background(Color.Black.copy(alpha = 0.78f), RoundedCornerShape(28.dp)).glassPanel(RoundedCornerShape(28.dp)).padding(horizontal = 28.dp, vertical = 18.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) { content() }
    }

    /** 竖排按钮；当前项（手柄 / 遥控器选中）高亮，手机直接点 */
    @Composable
    private fun MenuButtons(labels: List<String>, columns: Int = 1, onActivate: (Int) -> Unit) {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            labels.indices.chunked(columns).forEach { rowItems ->
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    rowItems.forEach { i ->
                        val selected = i == menuIndex
                        Box(
                            Modifier
                                .width(if (columns > 1) 250.dp else 240.dp)
                                .background(if (selected) AcColors.accent else Color.White.copy(alpha = 0.1f), RoundedCornerShape(14.dp))
                                .border(1.dp, Color.White.copy(alpha = if (selected) 0.6f else 0.15f), RoundedCornerShape(14.dp))
                                .clickable { menuIndex = i; onActivate(i) }
                                .padding(vertical = 12.dp, horizontal = 8.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(labels[i], color = Color.White, fontSize = 16.sp, maxLines = 1,
                                fontWeight = if (selected) FontWeight.Bold else FontWeight.Normal)
                        }
                    }
                }
            }
        }
    }
}

private const val MENU_COLUMNS = 2

/** 画面按 16:9 居中，不拉伸：默认完整显示（四周黑边），可选铺满（裁边） */
private class AspectFrame(context: Context) : FrameLayout(context) {
    /** true：铺满屏幕，超出部分裁掉（手机 20:9 屏幕上下裁一点） */
    var fill = false

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = View.MeasureSpec.getSize(widthMeasureSpec)
        val h = View.MeasureSpec.getSize(heightMeasureSpec)
        val wider = w * 9 > h * 16
        val (cw, ch) = if (wider != fill) (h * 16 / 9) to h else w to (w * 9 / 16)
        super.onMeasure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY))
        val child = getChildAt(0) ?: return
        child.measure(View.MeasureSpec.makeMeasureSpec(cw, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(ch, View.MeasureSpec.EXACTLY))
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        val child = getChildAt(0) ?: return
        val x = (width - child.measuredWidth) / 2
        val y = (height - child.measuredHeight) / 2
        child.layout(x, y, x + child.measuredWidth, y + child.measuredHeight)
    }
}
