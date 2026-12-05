package com.anyplay.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.net.SocketTimeoutException

/**
 * 在家自动找到 NAS 上的 ACPlay 网关并拿到口令，顾客不用手填（和苹果版 GatewayDiscovery 一致）。
 * 网关只回局域网 / Tailscale 来源（Gateway/acplay_gateway.py discovery_responder）。
 * 广播 + 本网段逐个地址都发：有的路由器 / 无线 AP 会丢广播。
 */
object GatewayDiscovery {
    private const val PORT = 9310
    private val PROBE = "ACPLAY-GATEWAY-DISCOVER".toByteArray()

    suspend fun find(timeoutMs: Int = 1500): GatewayConfig? = withContext(Dispatchers.IO) {
        runCatching {
            DatagramSocket().use { socket ->
                socket.broadcast = true
                targets().forEach { address ->
                    runCatching { socket.send(DatagramPacket(PROBE, PROBE.size, address, PORT)) }
                }
                val deadline = System.currentTimeMillis() + timeoutMs
                val buffer = ByteArray(1024)
                while (true) {
                    val left = deadline - System.currentTimeMillis()
                    if (left <= 0) break
                    socket.soTimeout = left.toInt()
                    val packet = DatagramPacket(buffer, buffer.size)
                    try {
                        socket.receive(packet)
                    } catch (e: SocketTimeoutException) {
                        break
                    }
                    parse(String(packet.data, 0, packet.length), packet.address.hostAddress ?: continue)?.let { return@use it }
                }
                null
            }
        }.getOrNull()
    }

    /** 网关回包：{"acplay_gateway": 版本, "port": 9310, "token": 口令} */
    fun parse(text: String, from: String): GatewayConfig? = runCatching {
        val json = JSONObject(text)
        if (!json.has("acplay_gateway")) return null
        val token = json.getString("token").takeIf { it.length >= 16 } ?: return null
        GatewayConfig("$from:${json.optInt("port", PORT)}", token)
    }.getOrNull()

    /** 255.255.255.255、各局域网卡的网段广播地址，以及 /24 内每个地址 */
    private fun targets(): List<InetAddress> {
        val result = mutableListOf<InetAddress>(InetAddress.getByName("255.255.255.255"))
        NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
            .filter { it.isUp && !it.isLoopback && !it.isPointToPoint }
            .flatMap { it.interfaceAddresses }
            .filter { it.address is Inet4Address && it.address.isSiteLocalAddress }
            .forEach { ia ->
                ia.broadcast?.let { result += it }
                val b = ia.address.address
                for (last in 1..254) {
                    if (last == (b[3].toInt() and 0xFF)) continue
                    result += InetAddress.getByAddress(byteArrayOf(b[0], b[1], b[2], last.toByte()))
                }
            }
        return result.distinct()
    }
}
