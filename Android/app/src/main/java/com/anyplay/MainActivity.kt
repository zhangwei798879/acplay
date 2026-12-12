package com.anyplay

import android.graphics.Color
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import com.anyplay.chiaki.Codec
import com.anyplay.chiaki.ConnectInfo
import com.anyplay.chiaki.ConnectVideoProfile
import com.anyplay.chiaki.DiscoveryHost
import com.anyplay.chiaki.VideoFPSPreset
import com.anyplay.chiaki.VideoResolutionPreset
import com.anyplay.core.HostStore
import com.anyplay.core.PsDiscovery
import com.anyplay.core.SavedHost
import com.anyplay.stream.StreamActivity
import com.anyplay.ui.AcplayTheme
import com.anyplay.ui.HomeScreen
import com.anyplay.ui.PairingDialog
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 首页：点主机卡片 → 没配对就配对（配对成功直接开串流）→ 待机就先唤醒、等它开机 → 进串流。
 * 和苹果版"第二次起零步骤：打开 App → 按 ✕ → 进游戏"一致。
 */
class MainActivity : ComponentActivity() {
    private val discovery by lazy { PsDiscovery(lifecycleScope) }
    private val store by lazy { HostStore(this) }

    private var pairing by mutableStateOf<DiscoveryHost?>(null)
    /** 相机扫到的 acplay://gateway 链接 */
    private var incomingGateway by mutableStateOf<com.anyplay.core.GatewayConfig?>(null)

    private fun handleLink(intent: android.content.Intent?) {
        val config = intent?.dataString?.let { com.anyplay.core.GatewayConfig.fromShareLink(it) } ?: return
        incomingGateway = config
        editingGateway = true
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        handleLink(intent)
    }
    private var renaming by mutableStateOf<SavedHost?>(null)
    private var info by mutableStateOf<Pair<SavedHost, DiscoveryHost>?>(null)
    private var addingHost by mutableStateOf(false)
    private var editingGateway by mutableStateOf(false)
    private var waking by mutableStateOf<String?>(null)
    private var opening = false
    private var lastStreamAt = 0L
    private var wakeJob: Job? = null
    /** 配了网关时，本地发现不到的已配对主机由网关查到的状态（键：主机 MAC 大写） */
    private var remote by mutableStateOf<Map<String, com.anyplay.core.Gateway.RemoteHost>>(emptyMap())
    private var remoteJob: Job? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        com.anyplay.core.RemoteDirect.load(this)
        if (savedInstanceState == null) handleLink(intent)
        // 背景永远是深色，状态栏和导航栏用白色图标
        enableEdgeToEdge(SystemBarStyle.dark(Color.TRANSPARENT), SystemBarStyle.dark(Color.TRANSPARENT))
        val demo = BuildConfig.DEBUG && intent.getBooleanExtra("demoHosts", false)
        if (BuildConfig.DEBUG) com.anyplay.core.Rendezvous.debugSkip =
            intent.getStringExtra("skipBrokers")?.split(',')?.mapNotNull { it.trim().toIntOrNull() }?.toSet() ?: emptySet()
        // 调试：--es importBackground <app 私有目录里的文件路径> 启动时存成自定义背景（测试图片 / GIF / 视频的保存和显示）
        if (BuildConfig.DEBUG) intent.getStringExtra("importBackground")?.let { path ->
            runCatching { com.anyplay.ui.CustomBackground.save(this, android.net.Uri.fromFile(java.io.File(path))) }
                .onFailure { android.util.Log.w("Background", "import failed: $it") }
        }
        // 调试：--es remoteHost 192.168.1.23 在首页放一张不在本地网段的 PS4（PS4 不回应外网发现，远程测试用）
        val remote = if (BuildConfig.DEBUG) intent.getStringExtra("remoteHost") else null
        setContent {
            AcplayTheme {
                val hosts by discovery.hosts.collectAsStateWithLifecycle()
                val firstScanDone by discovery.firstScanDone.collectAsStateWithLifecycle()
                val saved by store.hosts.collectAsStateWithLifecycle()
                Box {
                    HomeScreen(
                        withSavedHosts((if (demo) demoHosts + hosts else hosts) + listOfNotNull(remote?.let { ip ->
                            DiscoveryHost(DiscoveryHost.State.READY, 997U, ip, "09008031", null, "PS4 $ip", "PS4",
                                saved.firstOrNull { it.address == ip }?.mac, null, null)
                        }), saved), firstScanDone,
                        paired = saved.map { it.mac }.toSet(),
                        waking = waking,
                        aliases = saved.mapNotNull { h -> h.alias?.let { h.mac to it } }.toMap(),
                        onHostClick = ::open,
                        // 长按已配对的主机：改名（只改本机显示）
                        // 长按已配对的主机：主机信息（里面可以重命名、删除配对）
                        onHostLongClick = { host -> store.find(host.hostId)?.let { info = it to host } },
                        onAddHost = { addingHost = true },
                        onGateway = { editingGateway = true },
                        openBackgroundUpload = BuildConfig.DEBUG && intent.getBooleanExtra("openBackgroundUpload", false),
                    )
                    if (editingGateway) com.anyplay.ui.GatewayDialog(incomingGateway, onDismiss = { editingGateway = false; incomingGateway = null })
                    if (addingHost) {
                        com.anyplay.ui.AddHostDialog(
                            onFound = { host ->
                                addingHost = false
                                if (store.find(host.hostId) != null) open(host) else pairing = host
                            },
                            onDismiss = { addingHost = false },
                        )
                    }
                    info?.let { (savedHost, host) ->
                        com.anyplay.ui.HostInfoDialog(
                            saved = savedHost, discovered = host,
                            onRename = { info = null; renaming = savedHost },
                            onUnpair = { store.remove(savedHost.mac); info = null },
                            onDismiss = { info = null },
                        )
                    }
                    renaming?.let { host ->
                        com.anyplay.ui.RenameDialog(
                            current = host.alias ?: host.nickname,
                            onSave = { store.rename(host.mac, it); renaming = null },
                            onReset = { store.rename(host.mac, null); renaming = null },
                            onDismiss = { renaming = null },
                        )
                    }
                    pairing?.let { host ->
                        PairingDialog(
                            host,
                            onPaired = { regist ->
                                store.save(regist, host.hostAddr ?: "")
                                pairing = null
                                Toast.makeText(this@MainActivity, R.string.pair_success, Toast.LENGTH_SHORT).show()
                                // 发现结果里可能没有主机 ID（远程直连），按配对拿到的 MAC 找刚存的记录
                                val mac = regist.serverMac.joinToString("") { "%02X".format(it) }
                                val savedHost = store.find(mac)
                                if (savedHost != null && host.hostAddr != null) stream(savedHost, host.hostAddr) else open(host)
                            },
                            onDismiss = { pairing = null },
                        )
                    }
                }
            }
        }
    }

    private fun open(host: DiscoveryHost) {
        val address = host.hostAddr ?: return
        val saved = store.find(host.hostId) ?: run { pairing = host; return }
        store.updateAddress(saved.mac, address)
        // 这张卡的状态来自家里的网关（人不在家）：本地唤醒包到不了，开机/唤醒都交给网关。
        // 经打洞问状态要几秒，期间再点不重复发起（11-20 店里实测连点两下 → 两个串流页互相顶掉）
        if (isRemote(saved)) {
            if (opening) return
            opening = true
            Toast.makeText(this, getString(R.string.stream_connecting, saved.alias ?: saved.nickname), Toast.LENGTH_SHORT).show()
            lifecycleScope.launch { try { openRemote(saved, address) } finally { opening = false } }
            return
        }
        when (host.state) {
            DiscoveryHost.State.READY -> stream(saved, address)
            DiscoveryHost.State.STANDBY -> wakeThenStream(saved, address)
            else -> lifecycleScope.launch { openRemote(saved, address) }
        }
    }

    /**
     * 本地发现不到（不在家 / PS4 不回应其他网段）：
     * 设置了家里的网关 → 问网关状态，待机就请网关唤醒、等开机后进画面（和苹果版 openRemote 一致）；
     * 没设置 → 按记下的地址试串流端口（PS4 待机时 9295 也能连上，这条只是兜底）
     */
    private suspend fun openRemote(saved: SavedHost, address: String) {
        val name = saved.alias ?: saved.nickname
        val config = com.anyplay.core.GatewayConfig.load(this)
        if (config == null) {
            if (com.anyplay.core.HostProbe.reachable(address)) stream(saved, address)
            else Toast.makeText(this, getString(R.string.host_not_reachable, name), Toast.LENGTH_LONG).show()
            return
        }
        try {
            when (com.anyplay.core.Gateway.state(config, address)) {
                com.anyplay.core.Gateway.HostState.READY -> stream(saved, config.streamAddress(address), viaTunnel = com.anyplay.core.Gateway.usingTunnel)
                com.anyplay.core.Gateway.HostState.NOT_FOUND ->
                    Toast.makeText(this, getString(R.string.gateway_host_not_found, name), Toast.LENGTH_LONG).show()
                com.anyplay.core.Gateway.HostState.STANDBY -> {
                    waking = saved.mac
                    com.anyplay.core.Gateway.wake(config, saved)
                    val deadline = System.currentTimeMillis() + 45_000
                    while (System.currentTimeMillis() < deadline) {
                        kotlinx.coroutines.delay(3000)
                        if (waking != saved.mac) return
                        if (com.anyplay.core.Gateway.state(config, address) == com.anyplay.core.Gateway.HostState.READY) {
                            waking = null
                            stream(saved, config.streamAddress(address), justWoke = true, viaTunnel = com.anyplay.core.Gateway.usingTunnel)
                            return
                        }
                    }
                    waking = null
                    Toast.makeText(this, R.string.wake_failed, Toast.LENGTH_LONG).show()
                }
            }
        } catch (e: com.anyplay.core.Gateway.Unauthorized) {
            Toast.makeText(this, R.string.gateway_bad_token, Toast.LENGTH_LONG).show()
        } catch (e: Exception) {
            waking = null
            Toast.makeText(this, R.string.gateway_unreachable, Toast.LENGTH_LONG).show()
        }
    }

    /**
     * 已配对但这次没发现到的主机也显示出来：配了网关就用网关查到的名字和开机/待机，
     * 否则灰色"未找到"，点了按地址直连
     */
    private fun withSavedHosts(discovered: List<DiscoveryHost>, saved: List<SavedHost>): List<DiscoveryHost> {
        val seen = discovered.mapNotNull { it.hostId?.uppercase() }.toSet()
        return discovered + saved.filter { it.mac.uppercase() !in seen }.map {
            val r = remote[it.mac.uppercase()]
            val state = when (r?.state) {
                com.anyplay.core.Gateway.HostState.READY -> DiscoveryHost.State.READY
                com.anyplay.core.Gateway.HostState.STANDBY -> DiscoveryHost.State.STANDBY
                else -> DiscoveryHost.State.UNKNOWN
            }
            DiscoveryHost(state, 997U, it.address, r?.systemVersion, null, r?.name ?: it.nickname,
                if (it.ps5) "PS5" else "PS4", it.mac, null, r?.runningApp)
        }
    }

    private fun isRemote(saved: SavedHost) =
        remote.containsKey(saved.mac.uppercase()) && discovery.hosts.value.none { it.hostId.equals(saved.mac, true) }

    /**
     * 页面可见时每 10 秒问一次网关：本地发现不到的已配对主机现在是开机还是待机、叫什么。
     * 核对网关回的主机 ID，店里/家里 DHCP 换了地址时不会把别的主机认成这台。
     */
    private fun refreshRemote() {
        remoteJob?.cancel()
        remoteJob = lifecycleScope.launch {
            // 还没设置远程连接：在家时自动找 NAS 上的网关，找到就直接绑定（顾客不用填地址和口令）
            if (com.anyplay.core.GatewayConfig.load(this@MainActivity) == null) {
                com.anyplay.core.GatewayDiscovery.find()?.let { found ->
                    com.anyplay.core.GatewayConfig.save(this@MainActivity, found)
                    Toast.makeText(this@MainActivity, R.string.gateway_auto_bound, Toast.LENGTH_LONG).show()
                }
            }
            while (true) {
                val config = com.anyplay.core.GatewayConfig.load(this@MainActivity)
                val local = discovery.hosts.value.mapNotNull { it.hostId?.uppercase() }.toSet()
                remote = if (config == null) emptyMap() else store.hosts.value
                    .filter { it.mac.uppercase() !in local }
                    .map { h -> async { h to runCatching { com.anyplay.core.Gateway.host(config, h.address) }.getOrNull() } }
                    .awaitAll()
                    .mapNotNull { (h, r) -> r?.takeIf { it.hostId == null || it.hostId.equals(h.mac, true) }?.let { h.mac.uppercase() to it } }
                    .toMap()
                kotlinx.coroutines.delay(10_000)
            }
        }
    }

    /** 发唤醒包，等主机报"已开机"（最多 40 秒，PS4 从待机醒来一般 15–25 秒）再进串流 */
    private fun wakeThenStream(saved: SavedHost, address: String) {
        val credential = saved.wakeCredential ?: return
        if (waking != null) return
        waking = saved.mac
        discovery.wake(address, credential, saved.ps5)
        wakeJob = lifecycleScope.launch {
            val ready = withTimeoutOrNull(40_000) {
                discovery.hosts.first { list -> list.any { it.hostId.equals(saved.mac, true) && it.state == DiscoveryHost.State.READY } }
            }
            waking = null
            if (ready != null) stream(saved, address, justWoke = true)
            else Toast.makeText(this@MainActivity, R.string.wake_failed, Toast.LENGTH_LONG).show()
        }
    }

    private fun stream(saved: SavedHost, address: String, justWoke: Boolean = false, viaTunnel: Boolean = false) {
        // 3 秒内只开一个串流页（两个串流页会抢本机隧道端口、互相顶掉网关会话）
        val now = android.os.SystemClock.elapsedRealtime()
        if (now - lastStreamAt < 3000) return
        lastStreamAt = now
        // 经打洞串流先用 720p（5G 实测稳定，调研第 9 节）
        val height = com.anyplay.core.StreamPrefs.height(this, saved.ps5).let { if (viaTunnel) minOf(it, 720) else it }
        val profile = com.anyplay.core.StreamPrefs.profile(height)
        startActivity(StreamActivity.intent(this, ConnectInfo(saved.ps5, address, saved.registKey, saved.morning, profile),
            saved.alias ?: remote[saved.mac.uppercase()]?.name ?: saved.nickname, justWoke, viaTunnel))
    }

    /** 调试：adb shell am start -n com.zhangwei.acplay/com.anyplay.MainActivity --ez demoHosts true
     *  用假主机把卡片画出来（截图检查样式用），和苹果版的 -AnyPlayOpenSheet 一样只在 Debug 版有效 */
    private val demoHosts = listOf(
        DiscoveryHost(DiscoveryHost.State.READY, 997U, "192.168.1.50", null, "00030010", "Living Room", "PS5", "demo1", null, null),
        DiscoveryHost(DiscoveryHost.State.STANDBY, 997U, "192.168.1.51", null, null, "Bedroom", "PS4", "demo2", null, null),
    )

    // 只在页面可见时广播找主机
    override fun onStart() {
        super.onStart()
        discovery.start()
        refreshRemote()
        // 远程直连：首页一出现就预连 MQTT，不在家点卡片时省掉 5G 上 2–4 秒（苹果版同）
        com.anyplay.core.GatewayConfig.load(this)?.takeIf { com.anyplay.core.RemoteDirect.enabled }?.let { c ->
            lifecycleScope.launch { com.anyplay.core.Rendezvous.prewarm(c.token) }
        }
    }

    override fun onStop() {
        wakeJob?.cancel()
        remoteJob?.cancel()
        waking = null
        discovery.stop()
        super.onStop()
    }
}
