package com.anyplay.core

import android.util.Log
import com.anyplay.chiaki.ChiakiLog
import com.anyplay.chiaki.CreateError
import com.anyplay.chiaki.DiscoveryHost
import com.anyplay.chiaki.Regist
import com.anyplay.chiaki.RegistEventCanceled
import com.anyplay.chiaki.RegistEventFailed
import com.anyplay.chiaki.RegistEventSuccess
import com.anyplay.chiaki.RegistHost
import com.anyplay.chiaki.RegistInfo
import com.anyplay.chiaki.Target
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/** 用主机屏幕上的 8 位 PIN 配对（chiaki 的 Regist），成功返回注册信息 */
object Pairing {
    class Failed : Exception("regist failed")

    /** 系统版本（发现结果里的 "09008031" = 9.00）决定 PS4 走哪一版注册协议，和上游注册页的三个选项对应 */
    fun target(host: DiscoveryHost): Target {
        if (host.isPS5) return Target.PS5_1
        val major = host.systemVersion?.take(2)?.toIntOrNull() ?: return Target.PS4_10
        return when {
            major >= 8 -> Target.PS4_10
            major >= 7 -> Target.PS4_9
            else -> Target.PS4_8
        }
    }

    suspend fun register(address: String, target: Target, accountId: ByteArray, pin: Int): RegistHost =
        suspendCancellableCoroutine { cont ->
            val log = ChiakiLog(ChiakiLog.Level.ALL.value and ChiakiLog.Level.VERBOSE.value.inv()) { _, text -> Log.i("Pairing", text) }
            var regist: Regist? = null
            try {
                regist = Regist(RegistInfo(target, address, false, null, accountId, pin), log) { event ->
                    val r = regist
                    when (event) {
                        is RegistEventSuccess -> cont.resume(event.host)
                        is RegistEventFailed -> cont.resumeWithException(Failed())
                        is RegistEventCanceled -> cont.cancel()
                    }
                    // 回调在 chiaki 的线程里，不能在这里 free 自己；交给主线程之外的下一步
                    Thread { r?.dispose() }.start()
                }
            } catch (e: CreateError) {
                cont.resumeWithException(e)
                return@suspendCancellableCoroutine
            }
            cont.invokeOnCancellation { regist?.stop() }
        }
}
