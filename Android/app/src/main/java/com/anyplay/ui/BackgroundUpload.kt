package com.anyplay.ui

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.webkit.MimeTypeMap
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.security.SecureRandom

/**
 * 扫码上传背景（第 3 阶段，11-20，和苹果版 BackgroundUpload.swift 一致）：本机在局域网临时开一个上传页，
 * 二维码里是 http://<本机局域网地址>:<随机端口>/<一次性口令>。手机连同一个 Wi-Fi 扫码，在浏览器里选文件上传，
 * 存成自定义背景（CustomBackground.save）。不经过任何外部服务器；传成功一次、关掉页面或 10 分钟没用就停。
 * 上传页是 assets 里的 bg-upload.html（和苹果版共用，协议写在文件开头）
 */
class BackgroundUploadServer(private val context: Context, private val onState: (State) -> Unit) {
    sealed class State {
        data object Starting : State()
        data class Waiting(val url: String) : State()
        data class Receiving(val progress: Float) : State()
        data object Done : State()
        data class Failed(val message: Int) : State()
    }

    private val token = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var socket: ServerSocket? = null
    @Volatile private var stopped = false
    var url: String? = null
        private set

    fun start() {
        val address = lanAddress() ?: return post(State.Failed(com.anyplay.R.string.bg_upload_no_network))
        val server = runCatching { ServerSocket(0) }.getOrElse { return post(State.Failed(com.anyplay.R.string.bg_upload_failed)) }
        socket = server
        url = "http://$address:${server.localPort}/$token"
        post(State.Waiting(url!!))
        main.postDelayed({ if (!stopped) { stop(); post(State.Failed(com.anyplay.R.string.bg_upload_timeout)) } }, 600_000)
        Thread {
            while (!stopped) {
                val client = runCatching { server.accept() }.getOrNull() ?: break
                Thread { handle(client) }.apply { isDaemon = true }.start()
            }
        }.apply { isDaemon = true; name = "bg-upload" }.start()
    }

    /** 关掉服务并收起二维码（服务关了二维码还挂着，手机扫了会打不开，11-20 Apple TV 实测） */
    fun stop() {
        stopped = true
        url = null
        runCatching { socket?.close() }
        main.removeCallbacksAndMessages(null)
    }

    private fun post(state: State) { main.post { onState(state) } }

    private fun handle(client: Socket) { client.use { sock ->
        sock.soTimeout = 30_000
        val input = BufferedInputStream(sock.getInputStream())
        val out = sock.getOutputStream()
        val head = readHead(input) ?: return
        val lines = head.split("\r\n")
        val parts = lines.first().split(" ")
        if (parts.size < 2) return reply(out, 400, JSONObject().put("error", "bad request"))
        val headers = lines.drop(1).mapNotNull { line ->
            val i = line.indexOf(':'); if (i <= 0) null else line.substring(0, i).trim().lowercase() to line.substring(i + 1).trim()
        }.toMap()
        val (method, path) = parts[0] to parts[1]
        if (method == "GET" && (path == "/$token" || path == "/$token/")) {
            val page = context.assets.open("bg-upload.html").use { it.readBytes() }
            return send(out, 200, "text/html; charset=utf-8", page)
        }
        if (method != "POST" || path != "/$token/upload") return reply(out, 404, JSONObject().put("error", "not found"))
        val length = headers["content-length"]?.toLongOrNull() ?: 0L
        if (length <= 0) return reply(out, 411, JSONObject().put("error", "length required"))
        if (length > CustomBackground.MAX_BYTES) return reply(out, 413, JSONObject().put("error", "file too large (50 MB max)"))
        val mime = headers["content-type"]?.substringBefore(';')?.trim() ?: ""
        val name = runCatching { URLDecoder.decode(headers["x-file-name"] ?: "", "UTF-8") }.getOrDefault("")
        val ext = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) ?: name.substringAfterLast('.', "bin")
        val temp = File(context.cacheDir, "upload-${System.nanoTime()}.$ext")
        try {
            var received = 0L
            var reported = 0f
            FileOutputStream(temp).use { file ->
                val buffer = ByteArray(256 * 1024)
                while (received < length) {
                    val n = input.read(buffer, 0, minOf(buffer.size.toLong(), length - received).toInt())
                    if (n < 0) throw java.io.EOFException()
                    file.write(buffer, 0, n)
                    received += n
                    val progress = received.toFloat() / length
                    if (progress - reported >= 0.02f || received == length) { reported = progress; post(State.Receiving(progress)) }
                }
            }
            CustomBackground.save(context, Uri.fromFile(temp))
            reply(out, 200, JSONObject().put("ok", true))
            stop()
            post(State.Done)
        } catch (e: CustomBackground.TooLarge) {
            reply(out, 413, JSONObject().put("error", context.getString(com.anyplay.R.string.bg_too_large)))
            url?.let { post(State.Waiting(it)) }
        } catch (e: CustomBackground.Unsupported) {
            reply(out, 415, JSONObject().put("error", context.getString(com.anyplay.R.string.bg_unsupported)))
            url?.let { post(State.Waiting(it)) }
        } catch (e: Exception) {
            Log.w("BackgroundUpload", "upload failed: $e")
            runCatching { reply(out, 500, JSONObject().put("error", e.javaClass.simpleName)) }
            url?.let { post(State.Waiting(it)) }
        } finally {
            temp.delete()
        }
    } }

    /** 读到空行为止（请求头最多 32 KB） */
    private fun readHead(input: BufferedInputStream): String? {
        val bytes = java.io.ByteArrayOutputStream()
        var match = 0
        val end = byteArrayOf(13, 10, 13, 10)
        while (bytes.size() < 32 * 1024) {
            val b = input.read()
            if (b < 0) return null
            bytes.write(b)
            match = if (b.toByte() == end[match]) match + 1 else if (b == 13) 1 else 0
            if (match == 4) return bytes.toString("UTF-8").removeSuffix("\r\n\r\n")
        }
        return null
    }

    private fun reply(out: OutputStream, status: Int, json: JSONObject) {
        send(out, status, "application/json", json.toString().toByteArray())
    }

    private fun send(out: OutputStream, status: Int, type: String, body: ByteArray) {
        val reason = mapOf(200 to "OK", 400 to "Bad Request", 404 to "Not Found", 411 to "Length Required",
            413 to "Payload Too Large", 415 to "Unsupported Media Type", 500 to "Internal Server Error")[status] ?: "OK"
        out.write("HTTP/1.1 $status $reason\r\nContent-Type: $type\r\nContent-Length: ${body.size}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".toByteArray())
        out.write(body)
        out.flush()
    }

    companion object {
        /** 本机的局域网 IPv4：优先 Wi-Fi（wlan*）和有线（eth*），跳过回环、蜂窝（rmnet*）和 VPN（tun*） */
        fun lanAddress(): String? = runCatching {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback && !it.isVirtual && (it.name.startsWith("wlan") || it.name.startsWith("eth") || it.name.startsWith("en")) }
                .sortedBy { if (it.name.startsWith("wlan") || it.name.startsWith("eth")) 0 else 1 }
                .flatMap { nic -> nic.inetAddresses.toList().filterIsInstance<Inet4Address>().filter { it.isSiteLocalAddress } }
                .firstOrNull()?.hostAddress
        }.getOrNull()
    }
}
