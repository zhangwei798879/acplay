package com.anyplay.core

import android.content.Context
import android.net.Uri
import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale

/**
 * 正版主机（PS5 / 没开 FTP 的 PS4）的 Account ID：网页登录 PlayStation Network → 授权码 → access token → user_id。
 * 和苹果版 PSNLogin.swift 同一套参数（流程来自 chiaki-ng gui/src/psnaccountid.cpp、scripts/psn-account-id.py），
 * 11-16 用户实测脚本拿到正确 ID。令牌用完即丢，只保存 8 字节 Account ID（不是密码，同一账号永远不变）。
 * 注意：client id 是索尼遥控游玩官方客户端的，商业发布是否能沿用见 docs/STAGE2_PLAN.md。
 */
object PsnLogin {
    private const val CLIENT_ID = "ba495a24-818c-472b-b12d-ff231c1b5745"
    private const val CLIENT_SECRET = "mvaiZkRsAsI1IBkY"
    const val REDIRECT_URI = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    private const val TOKEN_URL = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token"
    private const val SCOPE = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"

    class Failed(message: String) : Exception(message)

    fun loginUrl(locale: Locale = Locale.getDefault()): String {
        val lang = locale.language.ifEmpty { "en" }
        val region = locale.country.ifEmpty { "US" }
        return Uri.parse("https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize").buildUpon()
            .appendQueryParameter("service_entity", "urn:service-entity:psn")
            .appendQueryParameter("response_type", "code")
            .appendQueryParameter("client_id", CLIENT_ID)
            .appendQueryParameter("redirect_uri", REDIRECT_URI)
            .appendQueryParameter("scope", SCOPE)
            .appendQueryParameter("request_locale", "${lang}_$region")
            .appendQueryParameter("ui", "pr")
            .appendQueryParameter("service_logo", "ps")
            .appendQueryParameter("layout_type", "popup")
            .appendQueryParameter("smcid", "remoteplay")
            .appendQueryParameter("prompt", "always")
            .appendQueryParameter("PlatformPrivacyWs1", "minimal")
            .build().toString()
    }

    /** 登录页最后跳到 REDIRECT_URI?code=…：拦下这个跳转取授权码 */
    fun authorizationCode(url: String): String? {
        if (!url.startsWith(REDIRECT_URI)) return null
        return Uri.parse(url).getQueryParameter("code")?.takeIf { it.isNotEmpty() }
    }

    /** user_id（十进制字符串）→ 8 字节小端 = chiaki 用的 Account ID */
    fun accountIdFromUserId(userId: String): ByteArray? {
        val value = userId.toULongOrNull() ?: return null
        return ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(value.toLong()).array()
    }

    suspend fun fetchAccountId(code: String): ByteArray = withContext(Dispatchers.IO) {
        val auth = "Basic " + Base64.encodeToString("$CLIENT_ID:$CLIENT_SECRET".toByteArray(), Base64.NO_WRAP)
        fun enc(s: String) = URLEncoder.encode(s, "UTF-8")
        val form = "grant_type=authorization_code&code=${enc(code)}&scope=${enc(SCOPE)}&redirect_uri=${enc(REDIRECT_URI)}"
        val token = request(URL(TOKEN_URL), auth, form).optString("access_token").ifEmpty { throw Failed("no access_token") }
        val info = request(URL("$TOKEN_URL/" + Uri.encode(token)), auth, null)
        accountIdFromUserId(info.optString("user_id")) ?: throw Failed("no user_id")
    }

    private fun request(url: URL, auth: String, form: String?): JSONObject {
        val c = url.openConnection() as HttpURLConnection
        try {
            c.connectTimeout = 15_000
            c.readTimeout = 15_000
            c.setRequestProperty("Authorization", auth)
            if (form != null) {
                c.requestMethod = "POST"
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/x-www-form-urlencoded")
                c.outputStream.use { it.write(form.toByteArray()) }
            }
            if (c.responseCode != 200) throw Failed("http ${c.responseCode}")
            return JSONObject(c.inputStream.bufferedReader().readText())
        } finally {
            c.disconnect()
        }
    }

    // ---- 最近一次登录得到的 Account ID：配同一账号的其他主机时直接选（苹果版 HostStore.psnAccountID） ----

    private fun prefs(context: Context) = context.getSharedPreferences("psn", Context.MODE_PRIVATE)

    fun saved(context: Context): ByteArray? = prefs(context).getString("account_id", null)
        ?.let { runCatching { Base64.decode(it, Base64.DEFAULT) }.getOrNull() }?.takeIf { it.size == 8 }

    fun save(context: Context, id: ByteArray) {
        prefs(context).edit().putString("account_id", Base64.encodeToString(id, Base64.NO_WRAP)).apply()
    }
}
