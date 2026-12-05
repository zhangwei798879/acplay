package com.anyplay.core

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * 家里 NAS 上的 ACPlay 网关（Gateway/acplay_gateway.py），和苹果版 Gateway.swift 同一套接口。
 * 人不在家时替 App 问主机是开机还是待机、代发唤醒；画面不经过网关。
 */
data class GatewayConfig(val address: String, val token: String) {
    val baseUrl: String get() = (if ("://" in address) address else "http://$address").trimEnd('/')

    /** 网关地址里的主机名（去掉协议和端口） */
    val host: String get() = runCatching { java.net.URI(baseUrl).host }.getOrNull() ?: address.substringBefore(':')

    /**
     * 串流连哪里：网关填的是内网/Tailscale 地址 → 能直接到主机的内网 IP；
     * 填的是域名或公网 IP（路由器做了端口转发）→ 串流也连这个域名，由路由器转给主机。
     * 同一个公网地址后面一组串流端口只能转给一台主机（11-15 店里 shop 域名方案）。
     */
    fun streamAddress(consoleAddress: String): String = if (isLanHost(host)) consoleAddress else host

    /**
     * 扫码添加：已连上的设备把地址和口令放进二维码，新设备扫码导入，不用手输口令（11-16 用户提出）。
     * 格式 acplay://gateway?address=…&token=…，和苹果版 GatewayConfig.shareURL 相同
     */
    val shareLink: String
        get() = android.net.Uri.Builder().scheme("acplay").authority("gateway")
            .appendQueryParameter("address", address).appendQueryParameter("token", token).build().toString()

    companion object {
        /** 解析扫到的内容；不是 ACPlay 网关链接或口令太短（网关要求至少 16 位）返回 null */
        fun fromShareLink(text: String): GatewayConfig? {
            val uri = runCatching { android.net.Uri.parse(text.trim()) }.getOrNull() ?: return null
            if (!uri.scheme.equals("acplay", true) || !uri.host.equals("gateway", true)) return null
            val address = uri.getQueryParameter("address")?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            val token = uri.getQueryParameter("token")?.takeIf { it.length >= 16 } ?: return null
            return GatewayConfig(address, token)
        }

        fun isLanHost(host: String): Boolean {
            if ('.' !in host || host.endsWith(".local") || host.endsWith(".ts.net")) return true
            val p = host.split('.').map { it.toIntOrNull() ?: return false }
            if (p.size != 4) return false
            return p[0] == 10 || p[0] == 127 || (p[0] == 172 && p[1] in 16..31) || (p[0] == 192 && p[1] == 168) ||
                (p[0] == 100 && p[1] in 64..127)   // Tailscale 地址段
        }

        private fun prefs(context: Context) = context.getSharedPreferences("gateway", Context.MODE_PRIVATE)

        fun load(context: Context): GatewayConfig? {
            val p = prefs(context)
            val address = p.getString("address", null) ?: return null
            val token = p.getString("token", null) ?: return null
            return GatewayConfig(address, token)
        }

        fun save(context: Context, config: GatewayConfig?) {
            val e = prefs(context).edit()
            if (config == null) e.clear() else e.putString("address", config.address).putString("token", config.token)
            e.apply()
        }
    }
}

object Gateway {
    enum class HostState { READY, STANDBY, NOT_FOUND }

    class Unauthorized : Exception()
    class Unreachable : Exception()

    suspend fun ping(config: GatewayConfig) {
        request(config, "/api/v1/ping")
    }

    suspend fun state(config: GatewayConfig, address: String): HostState =
        host(config, address)?.state ?: HostState.NOT_FOUND

    /** 网关在家里查到的一台主机：首页卡片和主机信息远程时用它显示名字、状态（11-15：之前一律显示"未找到"） */
    data class RemoteHost(
        val state: HostState,
        val name: String?,
        val hostId: String?,
        val systemVersion: String?,
        val runningApp: String?,
    )

    suspend fun host(config: GatewayConfig, address: String): RemoteHost? {
        val json = request(config, "/api/v1/hosts/$address")
        if (!json.optBoolean("found")) return null
        fun text(key: String) = json.optString(key).takeIf { it.isNotBlank() }
        return RemoteHost(
            state = if (json.optString("state") == "ready") HostState.READY else HostState.STANDBY,
            name = text("name"), hostId = text("host_id"),
            systemVersion = text("system_version"), runningApp = text("running_app"),
        )
    }

    suspend fun wake(config: GatewayConfig, host: SavedHost) {
        val body = JSONObject().put("address", host.address).put("credential", host.wakeCredentialHex ?: "").put("ps5", host.ps5)
        request(config, "/api/v1/wake", body.toString())
    }

    /** HTTP 刚失败过就先不试（避免每次都等超时），直接走打洞隧道 */
    @Volatile private var httpDownUntil = 0L

    /** 现在是不是经打洞隧道连网关（不在家、没开 Tailscale）：串流也要走打洞（苹果版 Gateway.usingTunnel） */
    val usingTunnel: Boolean get() = RemoteDirect.enabled && System.currentTimeMillis() < httpDownUntil

    private suspend fun request(config: GatewayConfig, path: String, body: String? = null): JSONObject {
        // 远程直连（V0）：HTTP 连不上就经打洞隧道调同一个接口；关掉开关回到只用 HTTP
        if (!RemoteDirect.enabled) return http(config, path, body, 6000)
        if (usingTunnel) return RemoteLink.request(config.token, path, body)
        return try {
            http(config, path, body, 3000)
        } catch (e: Unreachable) {
            httpDownUntil = System.currentTimeMillis() + 60_000
            RemoteLink.request(config.token, path, body)
        }
    }

    private suspend fun http(config: GatewayConfig, path: String, body: String?, timeout: Int): JSONObject = withContext(Dispatchers.IO) {
        val conn = try {
            (URL(config.baseUrl + path).openConnection() as HttpURLConnection).apply {
                connectTimeout = timeout
                readTimeout = timeout
                setRequestProperty("Authorization", "Bearer ${config.token}")
                if (body != null) {
                    requestMethod = "POST"
                    doOutput = true
                    setRequestProperty("Content-Type", "application/json")
                    outputStream.use { it.write(body.toByteArray()) }
                }
            }
        } catch (e: Exception) {
            throw Unreachable()
        }
        try {
            val code = try { conn.responseCode } catch (e: Exception) { throw Unreachable() }
            if (code == 401) throw Unauthorized()
            if (code != 200) throw Unreachable()
            JSONObject(conn.inputStream.bufferedReader().use { it.readText() })
        } finally {
            conn.disconnect()
        }
    }
}
