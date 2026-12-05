package com.anyplay.core

import android.util.Log
import com.anyplay.chiaki.CreateError
import com.anyplay.chiaki.DiscoveryHost
import com.anyplay.chiaki.DiscoveryService
import com.anyplay.chiaki.DiscoveryServiceOptions
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import java.net.InetSocketAddress

/**
 * 局域网主机发现：chiaki 的发现服务每 500 毫秒广播一次，连续 3 次没回应就算掉线。
 * 页面可见时 start()，切到后台 stop()，不在后台空广播。
 * 和苹果版 Discovery.swift 一样，第一轮找完（3 秒）后才允许界面说"没有找到主机"。
 */
class PsDiscovery(private val scope: CoroutineScope) {
    private companion object {
        const val TAG = "PsDiscovery"
        const val PORT = 987
        const val FIRST_SCAN_MS = 3000L
        /** 每 0.5 秒广播一次；连续 24 次（约 12 秒，和苹果版 Discovery.expiry 一致）没回应才算消失。
         *  原来是 3 次（1.5 秒）：PS5 待机时回应不稳，卡片在"待机 / 未找到"之间来回跳（11-16 店里实测） */
        const val PING_MS = 500L
        const val DROP_PINGS = 24L
    }

    private val _hosts = MutableStateFlow<List<DiscoveryHost>>(emptyList())
    val hosts: StateFlow<List<DiscoveryHost>> = _hosts

    private val _firstScanDone = MutableStateFlow(false)
    val firstScanDone: StateFlow<Boolean> = _firstScanDone

    private var service: DiscoveryService? = null
    private var timer: Job? = null

    fun start() {
        if (service != null) return
        service = try {
            DiscoveryService(
                DiscoveryServiceOptions(16U, DROP_PINGS.toULong(), PING_MS.toULong(), InetSocketAddress("255.255.255.255", PORT)),
            ) { list -> _hosts.value = list }
        } catch (e: CreateError) {
            Log.e(TAG, "发现服务启动失败: $e")
            null
        }
        timer = scope.launch(Dispatchers.Main) {
            delay(FIRST_SCAN_MS)
            _firstScanDone.value = true
        }
    }

    /** 唤醒待机的主机（用配对时拿到的注册密钥当凭据） */
    fun wake(address: String, credential: ULong, ps5: Boolean) {
        DiscoveryService.wakeup(service, address, credential, ps5)
    }

    fun stop() {
        timer?.cancel()
        service?.dispose()
        service = null
    }
}
