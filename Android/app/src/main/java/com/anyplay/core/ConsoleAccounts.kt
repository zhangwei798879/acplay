package com.anyplay.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.BufferedReader
import java.io.ByteArrayOutputStream
import java.io.InputStreamReader
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket

/**
 * 破解机（GoldHEN 开启 FTP）上直接读取本地用户和 PSN Account ID，免去手动查询。
 * 和苹果版 ConsoleAccounts.swift 同一套路径和偏移（10-28 店里实测，11-12 安卓上再次验证）：
 *   /system_data/priv/home/<8 位十六进制>/config.dat 偏移 0x100 的 8 字节 = Account ID
 *   /user/home/<同一目录>/username.dat = 用户名
 */
object ConsoleAccounts {
    const val FTP_PORT = 2121
    private const val TIMEOUT_MS = 6000

    data class LocalUser(val directory: String, val name: String, val accountId: ByteArray)

    class Unavailable(message: String) : Exception(message)

    suspend fun fetchUsers(host: String): List<LocalUser> = withContext(Dispatchers.IO) {
        val ftp = try {
            Ftp(host).also { it.login() }
        } catch (e: Exception) {
            throw Unavailable("ftp: ${e.message}")   // 不是破解机，或 GoldHEN 没开 FTP
        }
        ftp.use {
            val users = userDirectories(ftp.list("/system_data/priv/home")).mapNotNull { dir ->
                val config = runCatching { ftp.retrieve("/system_data/priv/home/$dir/config.dat") }.getOrNull()
                val account = config?.let(::accountId) ?: return@mapNotNull null
                val name = runCatching { ftp.retrieve("/user/home/$dir/username.dat") }.getOrNull()?.let(::username)
                LocalUser(dir, name ?: dir, account)
            }
            if (users.isEmpty()) throw Unavailable("no activated users")
            users
        }
    }

    /** LIST 输出每行最后一列是目录名；用户目录是 8 位十六进制 */
    fun userDirectories(listing: String): List<String> =
        listing.lines().mapNotNull { line -> line.trim().split(" ").lastOrNull()?.takeIf { it.length == 8 && it.all(Char::isLetterOrDigit) && it.toLongOrNull(16) != null } }

    /** 未激活的账号这 8 字节全为 0 */
    fun accountId(config: ByteArray): ByteArray? {
        if (config.size < 0x108) return null
        val id = config.copyOfRange(0x100, 0x108)
        return if (id.any { it != 0.toByte() }) id else null
    }

    fun username(data: ByteArray): String? {
        val end = data.indexOfFirst { it == 0.toByte() }.let { if (it >= 0) it else data.size }
        return String(data, 0, end, Charsets.UTF_8).trim().ifEmpty { null }
    }

    /** 最小的被动模式 FTP 客户端：匿名登录、LIST、RETR，够读两个小文件用 */
    private class Ftp(private val host: String) : AutoCloseable {
        private val control = Socket().apply { connect(InetSocketAddress(host, FTP_PORT), TIMEOUT_MS); soTimeout = TIMEOUT_MS }
        private val reader = BufferedReader(InputStreamReader(control.getInputStream(), Charsets.UTF_8))
        private val writer: OutputStream = control.getOutputStream()

        fun login() {
            expect(reply(), 220)
            val user = command("USER anonymous")
            if (user.first == 331) expect(command("PASS anonymous"), 230) else expect(user, 230)
            expect(command("TYPE I"), 200)
        }

        fun list(path: String): String = String(transfer("LIST $path"), Charsets.UTF_8)
        fun retrieve(path: String): ByteArray = transfer("RETR $path")

        private fun transfer(cmd: String): ByteArray {
            val pasv = command("PASV")
            expect(pasv, 227)
            val nums = Regex("""(\d+),(\d+),(\d+),(\d+),(\d+),(\d+)""").find(pasv.second)?.groupValues
                ?: throw Exception("bad PASV reply")
            val port = nums[5].toInt() * 256 + nums[6].toInt()
            // 用控制连接的地址，不信任主机报的地址（隔着路由时会是内网地址）
            Socket().use { data ->
                data.connect(InetSocketAddress(host, port), TIMEOUT_MS)
                data.soTimeout = TIMEOUT_MS
                val start = command(cmd)
                if (start.first != 150 && start.first != 125) throw Exception("$cmd: ${start.second}")
                val out = ByteArrayOutputStream()
                data.getInputStream().copyTo(out)
                data.close()
                expect(reply(), 226)
                return out.toByteArray()
            }
        }

        private fun command(line: String): Pair<Int, String> {
            writer.write("$line\r\n".toByteArray(Charsets.UTF_8)); writer.flush()
            return reply()
        }

        /** 读一条回复，支持 "123-...多行...123 结束" 的格式 */
        private fun reply(): Pair<Int, String> {
            val first = reader.readLine() ?: throw Exception("connection closed")
            val code = first.take(3).toIntOrNull() ?: throw Exception("bad reply: $first")
            var text = first
            if (first.getOrNull(3) == '-') {
                while (true) {
                    val line = reader.readLine() ?: break
                    text += "\n" + line
                    if (line.startsWith("$code ")) break
                }
            }
            return code to text
        }

        private fun expect(reply: Pair<Int, String>, code: Int) {
            if (reply.first != code) throw Exception("expected $code, got ${reply.second}")
        }

        override fun close() {
            runCatching { command("QUIT") }
            runCatching { control.close() }
        }
    }
}
