package com.anyplay.core

import android.content.Context
import android.util.Base64
import com.anyplay.chiaki.RegistHost
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.json.JSONArray
import org.json.JSONObject

/**
 * 已配对的主机。和苹果版 HostStore 一样只存串流必需的东西：主机 MAC（发现时对号）、
 * 名字、注册密钥和 morning（建立会话用），以及上次的地址（主机没广播时也能直接连）。
 * 存在 App 私有目录（allowBackup=false，不进云备份）。
 */
data class SavedHost(
    /** 主机 MAC，大写十六进制，和发现结果里的 hostId 相同 */
    val mac: String,
    val nickname: String,
    val ps5: Boolean,
    val registKey: ByteArray,
    val morning: ByteArray,
    val address: String,
    /** 用户在 App 里起的名字（长按卡片改名）；空 = 跟主机上设置的名字 */
    val alias: String? = null,
) {
    /** 网关代发唤醒用：注册密钥本身（十六进制字符串，到第一个 0 字节为止） */
    val wakeCredentialHex: String?
        get() {
            val end = registKey.indexOfFirst { it == 0.toByte() }.let { if (it >= 0) it else registKey.size }
            return String(registKey, 0, end, Charsets.UTF_8).takeIf { it.isNotEmpty() }
        }

    /** 唤醒用的凭据：注册密钥是十六进制字符串（到第一个 0 字节为止） */
    val wakeCredential: ULong?
        get() {
            val end = registKey.indexOfFirst { it == 0.toByte() }.let { if (it >= 0) it else registKey.size }
            return String(registKey, 0, end, Charsets.UTF_8).toULongOrNull(16)
        }
}

class HostStore(context: Context) {
    private val prefs = context.getSharedPreferences("hosts", Context.MODE_PRIVATE)
    private val _hosts = MutableStateFlow(load())
    val hosts: StateFlow<List<SavedHost>> = _hosts

    fun find(mac: String?): SavedHost? = mac?.let { m -> _hosts.value.firstOrNull { it.mac.equals(m, ignoreCase = true) } }

    fun save(regist: RegistHost, address: String) {
        val host = SavedHost(
            mac = regist.serverMac.joinToString("") { "%02X".format(it) },
            nickname = regist.serverNickname,
            ps5 = regist.target.isPS5,
            registKey = regist.rpRegistKey,
            morning = regist.rpKey,
            address = address,
        )
        write(_hosts.value.filterNot { it.mac == host.mac } + host)
    }

    /** 主机换了地址（店里 DHCP 会变）时更新，下次直连用新地址 */
    fun updateAddress(mac: String, address: String) {
        val list = _hosts.value
        val old = list.firstOrNull { it.mac == mac } ?: return
        if (old.address == address) return
        write(list.map { if (it.mac == mac) it.copy(address = address) else it })
    }

    fun rename(mac: String, alias: String?) =
        write(_hosts.value.map { if (it.mac == mac) it.copy(alias = alias?.trim()?.ifEmpty { null }) else it })

    fun remove(mac: String) = write(_hosts.value.filterNot { it.mac == mac })

    private fun write(list: List<SavedHost>) {
        val array = JSONArray()
        list.forEach {
            array.put(JSONObject().apply {
                put("mac", it.mac); put("nickname", it.nickname); put("ps5", it.ps5)
                put("registKey", b64(it.registKey)); put("morning", b64(it.morning)); put("address", it.address)
                it.alias?.let { a -> put("alias", a) }
            })
        }
        prefs.edit().putString("list", array.toString()).apply()
        _hosts.value = list
    }

    private fun load(): List<SavedHost> {
        val raw = prefs.getString("list", null) ?: return emptyList()
        return runCatching {
            val array = JSONArray(raw)
            (0 until array.length()).map { i ->
                val o = array.getJSONObject(i)
                SavedHost(
                    o.getString("mac"), o.getString("nickname"), o.getBoolean("ps5"),
                    unb64(o.getString("registKey")), unb64(o.getString("morning")), o.getString("address"),
                    o.optString("alias").ifEmpty { null },
                )
            }
        }.getOrDefault(emptyList())
    }

    private fun b64(data: ByteArray) = Base64.encodeToString(data, Base64.NO_WRAP)
    private fun unb64(text: String) = Base64.decode(text, Base64.NO_WRAP)
}
