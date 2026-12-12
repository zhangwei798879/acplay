package com.anyplay.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.anyplay.BuildConfig
import com.anyplay.R

/** 和苹果版 AboutView（c6b9174）一致的网址 */
object AppLinks {
    /** 公开源代码（AGPL-3.0 要求向用户提供源代码获取方式） */
    const val SOURCE = "https://github.com/zhangwei798879/acplay"
    private const val SITE = "https://zhangwei798879.github.io/acplay/"

    /** 隐私政策 / 支持页按界面语言打开对应页面：后缀放在各语言的 strings.xml（site_suffix）里，和界面语言始终一致 */
    fun page(context: Context, name: String) = SITE + name + context.getString(R.string.site_suffix) + ".html"
    fun privacy(context: Context) = page(context, "privacy")
    fun support(context: Context) = page(context, "support")

    /** 用浏览器打开；电视盒子常常没有浏览器，打不开时把网址提示出来 */
    fun open(context: Context, url: String) {
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: ActivityNotFoundException) {
            Toast.makeText(context, context.getString(R.string.no_browser, url), Toast.LENGTH_LONG).show()
        }
    }
}

/** 更多 → 关于：版本、AGPL-3.0 / chiaki-ng 声明、源代码地址、隐私政策、支持、开源许可全文 */
@Composable
fun AboutDialog(onDismiss: () -> Unit) {
    val context = LocalContext.current
    val tv = isTv()
    var showLicenses by remember { mutableStateOf(false) }
    if (showLicenses) {
        LicensesDialog { showLicenses = false }
        return
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.about_title)) },
        text = {
            SelectionContainer {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Text(stringResource(R.string.about_version, BuildConfig.VERSION_NAME), color = Color.White.copy(alpha = 0.6f))
                    Spacer(Modifier.height(12.dp))
                    Text(stringResource(R.string.about_license))
                    Spacer(Modifier.height(8.dp))
                    Text(stringResource(R.string.about_source, AppLinks.SOURCE), color = Color.White.copy(alpha = 0.6f))
                    if (tv) {
                        // 电视一般没有浏览器，直接显示网址（和苹果 tvOS 一样）
                        Spacer(Modifier.height(8.dp))
                        Text(stringResource(R.string.about_privacy_url, AppLinks.privacy(context)), fontSize = 13.sp, color = Color.White.copy(alpha = 0.6f))
                        Text(stringResource(R.string.about_support_url, AppLinks.support(context)), fontSize = 13.sp, color = Color.White.copy(alpha = 0.6f))
                    }
                    Spacer(Modifier.height(12.dp))
                    Text(stringResource(R.string.about_trademark), fontSize = 13.sp, color = Color.White.copy(alpha = 0.6f))
                }
            }
        },
        confirmButton = {
            Row {
                if (!tv) {
                    TextButton(onClick = { AppLinks.open(context, AppLinks.privacy(context)) }) { Text(stringResource(R.string.privacy_policy)) }
                    TextButton(onClick = { AppLinks.open(context, AppLinks.support(context)) }) { Text(stringResource(R.string.support)) }
                    TextButton(onClick = { AppLinks.open(context, AppLinks.SOURCE) }) { Text(stringResource(R.string.source_code)) }
                }
                TextButton(onClick = { showLicenses = true }) { Text(stringResource(R.string.open_source_licenses)) }
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } },
    )
}

/** 第三方许可全文：和苹果版共用 Licenses.txt，再加安卓版独有的库（LicensesAndroid.txt）；按行懒加载 */
@Composable
private fun LicensesDialog(onDismiss: () -> Unit) {
    val context = LocalContext.current
    val missing = stringResource(R.string.licenses_missing)
    val lines = remember {
        fun read(name: String) = runCatching { context.assets.open(name).bufferedReader().use { it.readText() } }.getOrNull()
        val text = listOfNotNull(read("LicensesAndroid.txt"), read("Licenses.txt")).joinToString("\n\n")
        if (text.isBlank()) listOf(missing) else text.split("\n")
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.open_source_licenses)) },
        text = {
            // focusable：让遥控器能滚动
            LazyColumn(Modifier.heightIn(max = 520.dp).focusable()) {
                itemsIndexed(lines) { _, line ->
                    Text(line.ifEmpty { " " }, fontFamily = FontFamily.Monospace, fontSize = 11.sp)
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } },
    )
}
