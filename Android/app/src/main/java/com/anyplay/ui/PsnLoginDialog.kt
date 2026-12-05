package com.anyplay.ui

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.anyplay.R
import com.anyplay.core.PsnLogin
import kotlinx.coroutines.launch

/**
 * App 内登录 PlayStation Network 取 Account ID（苹果版 PSNLoginView）。
 * 店里平板多人共用：打开前和关闭后都清掉网页 Cookie / 存储，下一个人不会沿用上一个人的登录。
 * 密码只在索尼自己的网页里输入，App 只拦跳转里的一次性授权码。
 */
@SuppressLint("SetJavaScriptEnabled")
@Composable
fun PsnLoginDialog(onResult: (ByteArray?) -> Unit) {
    val scope = rememberCoroutineScope()
    var status by remember { mutableStateOf<Int?>(null) }
    var done by remember { mutableStateOf(false) }
    // 索尼登录页首次加载要十几秒（11-16 实测），加载完之前给个提示，不然只看到一片白
    var loading by remember { mutableStateOf(true) }

    fun clearWebData() {
        CookieManager.getInstance().removeAllCookies(null)
        CookieManager.getInstance().flush()
        WebStorage.getInstance().deleteAllData()
    }

    fun onCode(code: String) {
        if (done) return
        done = true
        status = R.string.psn_login_reading
        scope.launch {
            val id = runCatching { PsnLogin.fetchAccountId(code) }.getOrNull()
            if (id != null) onResult(id)
            else { status = R.string.psn_login_failed; done = false }
        }
    }

    Dialog(onDismissRequest = { onResult(null) }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(
            Modifier.fillMaxSize().background(Color(0xFF15151F)).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.psn_login_title), color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f))
                OutlinedButton(onClick = { onResult(null) }) { Text(stringResource(R.string.cancel)) }
            }
            Text(stringResource(R.string.psn_login_privacy), color = Color.White.copy(alpha = 0.6f), fontSize = 13.sp)
            // 苹果版 11-13 实测：登录页的"扫二维码"在内嵌网页里会被索尼拒绝，只能输数字码或账号密码
            Text(stringResource(R.string.psn_login_no_qr), color = Color(0xFFFF9F0A), fontSize = 13.sp)
            val shown: Int? = status ?: if (loading) R.string.psn_login_loading else null
            shown?.let { Text(stringResource(it), color = Color.White, fontSize = 14.sp) }
            Spacer(Modifier.padding(2.dp))
            AndroidView(
                modifier = Modifier.fillMaxWidth().weight(1f),
                factory = { context ->
                    clearWebData()
                    WebView(context).apply {
                        // 必须 MATCH_PARENT：AndroidView 默认给 WRAP_CONTENT，WebView 高度按内容算时网页的 html/body 100% 高度
                        // 解析成 0，索尼登录页塌成 320px 只占顶上一条、二维码显示不全（11-16 平板实测 html/body 计算高度均为 0）
                        layoutParams = android.view.ViewGroup.LayoutParams(
                            android.view.ViewGroup.LayoutParams.MATCH_PARENT, android.view.ViewGroup.LayoutParams.MATCH_PARENT)
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        // 页面里 target=_blank / window.open 的下一步直接在当前页打开（苹果版同样处理）
                        settings.setSupportMultipleWindows(false)
                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                val code = PsnLogin.authorizationCode(request.url.toString()) ?: return false
                                onCode(code)
                                return true
                            }

                            // 服务端 302 跳转在部分系统版本上不经过 shouldOverrideUrlLoading，这里再兜一次
                            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                                val code = PsnLogin.authorizationCode(url) ?: return super.onPageStarted(view, url, favicon)
                                view.stopLoading()
                                onCode(code)
                            }

                            // 只记主机和路径，不记参数里的授权码
                            override fun onPageFinished(view: WebView, url: String) {
                                val u = android.net.Uri.parse(url)
                                android.util.Log.i("PsnLogin", "page ${u.host}${u.path}")
                                loading = false
                            }

                            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: android.webkit.WebResourceError) {
                                android.util.Log.w("PsnLogin", "error ${request.url.host}${request.url.path} main=${request.isForMainFrame} ${error.errorCode} ${error.description}")
                            }

                            override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: android.webkit.WebResourceResponse) {
                                android.util.Log.w("PsnLogin", "http ${response.statusCode} ${request.url.host}${request.url.path} main=${request.isForMainFrame}")
                            }
                        }
                        webChromeClient = object : android.webkit.WebChromeClient() {
                            override fun onConsoleMessage(m: android.webkit.ConsoleMessage): Boolean {
                                android.util.Log.i("PsnLogin", "console ${m.messageLevel()} ${m.message().take(200)}")
                                return true
                            }
                        }
                        loadUrl(PsnLogin.loginUrl())
                    }
                },
                onRelease = { view ->
                    view.stopLoading()
                    view.clearCache(true)
                    view.clearHistory()
                    view.destroy()
                    clearWebData()
                },
            )
        }
    }
    DisposableEffect(Unit) { onDispose { clearWebData() } }
}

