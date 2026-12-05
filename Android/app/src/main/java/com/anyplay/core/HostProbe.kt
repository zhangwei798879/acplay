package com.anyplay.core

import com.anyplay.chiaki.DiscoveryHost
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket

/**
 * 按 IP 找主机（"手动添加主机"、远程直连用），和苹果版 Pairing.probe + 9295 兜底一致：
 * 1. 直接向这个地址发发现请求（PS4 987 / PS5 9302），同网段时能拿到名字、型号、系统版本；
 * 2. PS4 不回应其他网段（Tailscale / NAS 网关）的发现请求：串流端口 9295 能连上就按 PS4（系统 8.0+）继续。
 */
object HostProbe {
    private const val PS4_SEARCH = "SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00020020\n"
    private const val PS5_SEARCH = "SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00030010\n"

    fun isValidAddress(text: String): Boolean =
        Regex("""^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$""").matchEntire(text.trim())
            ?.groupValues?.drop(1)?.all { it.toInt() in 0..255 } == true

    suspend fun probe(address: String): DiscoveryHost? = withContext(Dispatchers.IO) {
        discover(address, 987, PS4_SEARCH) ?: discover(address, 9302, PS5_SEARCH)
            ?: if (reachableBlocking(address)) DiscoveryHost(
                DiscoveryHost.State.READY, 997U, address, "09008031", null, "PS4 $address", "PS4", null, null, null,
            ) else null
    }

    /** 串流端口能不能连上（发现不到时判断主机在不在） */
    suspend fun reachable(address: String): Boolean = withContext(Dispatchers.IO) { reachableBlocking(address) }

    private fun reachableBlocking(address: String): Boolean = runCatching {
        Socket().use { it.connect(InetSocketAddress(address, 9295), 1500) }
        true
    }.getOrDefault(false)

    private fun discover(address: String, port: Int, request: String): DiscoveryHost? = runCatching {
        DatagramSocket().use { socket ->
            socket.soTimeout = 1500
            val data = request.toByteArray()
            socket.send(DatagramPacket(data, data.size, InetAddress.getByName(address), port))
            val buf = ByteArray(2048)
            val packet = DatagramPacket(buf, buf.size)
            socket.receive(packet)
            val text = String(packet.data, 0, packet.length, Charsets.UTF_8)
            val fields = text.lines().mapNotNull { line ->
                val i = line.indexOf(':')
                if (i > 0) line.substring(0, i).trim().lowercase() to line.substring(i + 1).trim() else null
            }.toMap()
            val state = if (text.startsWith("HTTP/1.1 200")) DiscoveryHost.State.READY else DiscoveryHost.State.STANDBY
            DiscoveryHost(
                state, (fields["host-request-port"]?.toIntOrNull() ?: 997).toUShort(), address, fields["system-version"],
                fields["device-discovery-protocol-version"], fields["host-name"], fields["host-type"], fields["host-id"],
                fields["running-app-titleid"], fields["running-app-name"],
            )
        }
    }.getOrNull()
}
