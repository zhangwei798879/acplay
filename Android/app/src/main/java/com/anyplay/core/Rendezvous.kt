package com.anyplay.core

import android.content.Context
import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.DataInputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

/** 远程直连（不经 Tailscale、不经中转）的总开关，"远程连接"里可以关；和苹果版 RemoteDirect 一致 */
object RemoteDirect {
    @Volatile var enabled = true
        private set

    /** 存"上次的网关地址"用（Rendezvous.exchange） */
    @Volatile var appContext: Context? = null
        private set

    fun load(context: Context) {
        appContext = context.applicationContext
        enabled = context.getSharedPreferences("remote", Context.MODE_PRIVATE).getBoolean("direct", true)
    }

    fun set(context: Context, on: Boolean) {
        enabled = on
        context.getSharedPreferences("remote", Context.MODE_PRIVATE).edit().putBoolean("direct", on).apply()
    }
}

/**
 * 打洞信令：经 MQTT（TLS）和网关交换公网地址，格式和 Gateway/acplay_rendezvous.py、
 * 苹果版 Rendezvous 一致：版本(1)=1 | 类型(1) 1 OFFER / 2 ANSWER | 随机数(16) | 时间戳秒(4) | 密文地址(6) | 签名(16)
 */
object Rendezvous {
    /** 信令服务器，按顺序试：主服务器 3 秒没回应就换下一个（docs/SIGNALING_CHOICE.md）。和网关的
     *  ACPLAY_MQTT_BROKERS、苹果版 Rendezvous.brokers 保持一致 */
    data class Broker(val host: String, val port: Int = 8883, val username: String? = null, val password: String? = null)

    val brokers = listOf(Broker("broker.emqx.io"), Broker("broker.hivemq.com"))

    /** 调试：跳过这些服务器（模拟服务器坏了，测主备切换和"上次地址"），--es skipBrokers 0 或 0,1 */
    @Volatile var debugSkip: Set<Int> = emptySet()

    /** 等网关回应的时间：服务器在美国 / 欧洲，实测往返 0.2–0.7 秒 */
    private const val ANSWER_TIMEOUT_MS = 3_000

    class Keys(token: String) {
        private fun h(key: ByteArray, data: ByteArray): ByteArray =
            Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(key, "HmacSHA256")) }.doFinal(data)

        private val k = token.toByteArray()
        val topic = "acplay/" + h(k, "acplay-topic".toByteArray()).copyOf(16).joinToString("") { "%02x".format(it) }
        private val enc = h(k, "acplay-enc".toByteArray())
        private val mac = h(k, "acplay-mac".toByteArray())

        fun seal(type: Int, nonce: ByteArray, ip: String, port: Int): ByteArray {
            val parts = ip.split('.').map { it.toInt().toByte() }
            val plain = parts.toByteArray() + byteArrayOf((port shr 8).toByte(), port.toByte())
            val stream = h(enc, nonce + byteArrayOf(type.toByte()))
            val cipher = ByteArray(6) { (plain[it].toInt() xor stream[it].toInt()).toByte() }
            val ts = (System.currentTimeMillis() / 1000).toInt()
            val body = byteArrayOf(1, type.toByte()) + nonce + ByteBuffer.allocate(4).putInt(ts).array() + cipher
            return body + h(mac, body).copyOf(16)
        }

        /** 返回 (类型, 随机数, ip, 端口)；签名不对返回 null */
        fun open(data: ByteArray): Triple<Int, ByteArray, Pair<String, Int>>? {
            if (data.size != 44 || data[0].toInt() != 1) return null
            val body = data.copyOf(28)
            if (!h(mac, body).copyOf(16).contentEquals(data.copyOfRange(28, 44))) return null
            val type = data[1].toInt()
            val nonce = data.copyOfRange(2, 18)
            val stream = h(enc, nonce + byteArrayOf(type.toByte()))
            val plain = ByteArray(6) { (data[22 + it].toInt() xor stream[it].toInt()).toByte() }
            val ip = (0..3).joinToString(".") { (plain[it].toInt() and 0xff).toString() }
            val port = ((plain[4].toInt() and 0xff) shl 8) or (plain[5].toInt() and 0xff)
            return Triple(type, nonce, ip to port)
        }
    }

    /** 最小 MQTT 3.1.1（QoS 0）客户端，阻塞式，只在 IO 线程用 */
    class Link(token: String, broker: Broker) {
        val keys = Keys(token)
        private val socket: SSLSocket = (SSLSocketFactory.getDefault().createSocket() as SSLSocket).apply {
            connect(InetSocketAddress(broker.host, broker.port), 5_000)
            soTimeout = 5_000
            startHandshake()
        }
        private val input = DataInputStream(socket.inputStream)
        private val output: OutputStream = socket.outputStream
        private val writeLock = Any()

        init {
            val id = "acpand-" + ByteArray(6).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
            var flags = 0x02
            var payload = str(id)
            if (broker.username != null) {
                flags = flags or 0x80
                payload += str(broker.username)
                if (broker.password != null) { flags = flags or 0x40; payload += str(broker.password) }
            }
            send(0x10, str("MQTT") + byteArrayOf(4, flags.toByte(), 0, 60) + payload)
            val (type, ack) = read()
            if (type != 0x20 || ack.size < 2 || ack[1].toInt() != 0) throw IllegalStateException("connack")
            send(0x82, byteArrayOf(0, 1) + str(keys.topic + "/cli") + byteArrayOf(0))
            read()   // SUBACK
        }

        fun close() = runCatching { socket.close() }

        fun ping() = send(0xc0, ByteArray(0))

        /** 发 OFFER、等 ANSWER，返回网关公网地址 */
        fun exchange(ip: String, port: Int, timeoutMs: Int = ANSWER_TIMEOUT_MS): Pair<String, Int> {
            val nonce = ByteArray(16).also { SecureRandom().nextBytes(it) }
            send(0x30, str(keys.topic + "/srv") + keys.seal(1, nonce, ip, port))
            val deadline = System.currentTimeMillis() + timeoutMs
            while (System.currentTimeMillis() < deadline) {
                socket.soTimeout = (deadline - System.currentTimeMillis()).toInt().coerceAtLeast(1)
                val (type, body) = read()
                if (type shr 4 != 3 || body.size < 2) continue
                val tl = ((body[0].toInt() and 0xff) shl 8) or (body[1].toInt() and 0xff)
                val msg = keys.open(body.copyOfRange(2 + tl, body.size)) ?: continue
                if (msg.first == 2 && msg.second.contentEquals(nonce)) return msg.third
            }
            throw java.net.SocketTimeoutException("no answer")
        }

        private fun send(type: Int, body: ByteArray) {
            val out = java.io.ByteArrayOutputStream()
            out.write(type)
            var n = body.size
            do {
                var b = n % 128
                n /= 128
                if (n > 0) b = b or 0x80
                out.write(b)
            } while (n > 0)
            out.write(body)
            synchronized(writeLock) { output.write(out.toByteArray()); output.flush() }
        }

        private fun read(): Pair<Int, ByteArray> {
            val type = input.readUnsignedByte()
            var len = 0
            var mul = 1
            while (true) {
                val b = input.readUnsignedByte()
                len += (b and 127) * mul
                mul *= 128
                if (b and 128 == 0) break
            }
            val body = ByteArray(len)
            input.readFully(body)
            return type to body
        }

        private fun str(s: String): ByteArray {
            val d = s.toByteArray()
            return byteArrayOf((d.size shr 8).toByte(), d.size.toByte()) + d
        }
    }

    // ---- 常连池：首页出现就预连主服务器（5G 上现连要 2–4 秒），每 30 秒保活；备用服务器只在主服务器不通时现连；
    //      一次只做一个交换 ----
    private val mutex = Mutex()
    private val links = mutableMapOf<Int, Link>()
    private val pingers = mutableMapOf<Int, Thread>()
    private var linkToken: String? = null

    suspend fun prewarm(token: String) = runCatching { mutex.withLock { ready(0, token) } }

    private suspend fun ready(index: Int, token: String): Link = withContext(Dispatchers.IO) {
        if (linkToken != token) { dropAll(); linkToken = token }
        links[index]?.let { return@withContext it }
        val broker = brokers[index]
        val fresh = Link(token, broker)
        links[index] = fresh
        pingers[index] = Thread {
            while (true) {
                try { Thread.sleep(30_000) } catch (e: InterruptedException) { return@Thread }
                if (runCatching { fresh.ping() }.isFailure) { fresh.close(); return@Thread }
            }
        }.apply { isDaemon = true; start() }
        Log.i("Rendezvous", "mqtt ${broker.host} ready")
        fresh
    }

    private fun drop(index: Int) {
        pingers.remove(index)?.interrupt()
        links.remove(index)?.close()
    }

    private fun dropAll() = links.keys.toList().forEach { drop(it) }

    /**
     * 交换一次地址：依次试各个服务器（主服务器的常连接可能已经悄悄断了，先重连一次再换备用）；
     * 全都不通时退回上次成功拿到的网关地址：网关做了端口映射（店里、UPnP）时照样连得上
     */
    suspend fun exchange(token: String, ip: String, port: Int): Pair<String, Int> {
        val cacheKey = "peer_" + Keys(token).topic
        val prefs = RemoteDirect.appContext?.getSharedPreferences("remote", Context.MODE_PRIVATE)
        val peer = mutex.withLock {
            val attempts = brokers.indices.toMutableList().apply { if (links.containsKey(0)) add(0, 0) }
                .filter { it !in debugSkip }
            var result: Pair<String, Int>? = null
            for (index in attempts) {
                result = try {
                    withContext(Dispatchers.IO) { ready(index, token).exchange(ip, port) }
                } catch (e: Exception) {
                    Log.w("Rendezvous", "signaling ${brokers[index].host} failed: $e")
                    withContext(Dispatchers.IO) { drop(index) }
                    null
                }
                if (result != null) break
            }
            result
        }
        if (peer != null) {
            prefs?.edit()?.putString(cacheKey, "${peer.first}:${peer.second}")?.apply()
            return peer
        }
        val cached = prefs?.getString(cacheKey, null)
        val colon = cached?.lastIndexOf(':') ?: -1
        if (cached != null && colon > 0) {
            Log.w("Rendezvous", "signaling unreachable, trying last gateway address")
            return cached.substring(0, colon) to cached.substring(colon + 1).toInt()
        }
        throw java.net.SocketTimeoutException("no signaling server reachable")
    }
}

/**
 * 不在家时经打洞隧道调网关接口（查状态、唤醒）：只查询的隧道会话（主机 IP 0.0.0.0），建一次反复用；
 * 12 秒收不到网关任何包就当断了，下次请求重建（苹果版 RemoteLink）
 */
object RemoteLink {
    private val mutex = Mutex()
    private var handle = 0L

    suspend fun request(token: String, path: String, body: String?): JSONObject {
        repeat(2) { attempt ->
            val h = mutex.withLock { link(token, fresh = attempt > 0) }
            val out = arrayOfNulls<String>(1)
            val code = withContext(Dispatchers.IO) { TunnelNative.api(h, if (body == null) 0 else 1, path, body, 4000, out) }
            if (code == 401) throw Gateway.Unauthorized()
            if (code == 200) return runCatching { JSONObject(out[0] ?: "{}") }.getOrDefault(JSONObject())
            if (code > 0) throw Gateway.Unreachable()
        }
        throw Gateway.Unreachable()
    }

    private suspend fun link(token: String, fresh: Boolean): Long = withContext(Dispatchers.IO) {
        if (handle != 0L && (fresh || TunnelNative.idleMs(handle) > 12_000)) {
            TunnelNative.stop(handle)
            handle = 0
        }
        if (handle != 0L) return@withContext handle
        val h = Punch.open(token, "0.0.0.0") ?: throw Gateway.Unreachable()
        handle = h
        h
    }
}

/** STUN（C，阻塞）→ MQTT 交换 → 低 TTL + HELLO（C）；返回隧道句柄，失败 null。只在 IO 线程调用 */
object Punch {
    /**
     * 还开着的串流隧道（占着本机 9295/9296/9297）。新建串流隧道前先全部关掉：11-20 店里实测，
     * 一次点击启动了两个串流页、同时打洞，没关掉的那条一直占着端口，之后每次都"local ports busy"进不去。
     * 串流隧道一律经 close() 关，重复关是空操作（防止双重释放）
     */
    private val streams = mutableSetOf<Long>()

    @Synchronized fun close(handle: Long) {
        if (streams.remove(handle)) TunnelNative.stop(handle)
    }

    @Synchronized private fun closeStreams() {
        if (streams.isNotEmpty()) Log.w("Punch", "closing ${streams.size} leftover stream tunnel(s)")
        streams.forEach { TunnelNative.stop(it) }
        streams.clear()
    }

    suspend fun open(token: String, console: String): Long? {
        val stream = console != "0.0.0.0"
        if (stream) closeStreams()
        val out = arrayOfNulls<String>(1)
        val (h, port) = TunnelNative.open(out).let { it[0] to it[1].toInt() }
        if (h == 0L) { Log.w("Punch", "stun failed: ${out[0]}"); return null }
        val peer = try {
            Rendezvous.exchange(token, out[0] ?: "", port)
        } catch (e: Exception) {
            Log.w("Punch", "mqtt failed: $e")
            TunnelNative.stop(h)
            return null
        }
        val err = TunnelNative.connect(h, peer.first, peer.second, true, token, console)
        if (err != null) {
            Log.w("Punch", "connect failed: $err")
            TunnelNative.stop(h)
            return null
        }
        Log.i("Punch", "tunnel ready via ${peer.first}:${peer.second}")
        if (stream) synchronized(this) { streams.add(h) }
        return h
    }

    /** 串流中断线：新端口重查 STUN → MQTT → 低 TTL，会话不变（苹果版 checkTunnel） */
    suspend fun repunch(token: String, handle: Long): Boolean {
        val out = arrayOfNulls<String>(1)
        val port = TunnelNative.restun(handle, out)
        if (port < 0) return false
        return try {
            Rendezvous.exchange(token, out[0] ?: "", port)
            TunnelNative.repunch(handle)
        } catch (e: Exception) {
            false
        }
    }
}
