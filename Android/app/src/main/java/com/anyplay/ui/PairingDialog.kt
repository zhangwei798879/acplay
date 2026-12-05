package com.anyplay.ui

import android.util.Base64
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.anyplay.R
import com.anyplay.chiaki.DiscoveryHost
import com.anyplay.chiaki.RegistHost
import com.anyplay.core.ConsoleAccounts
import com.anyplay.core.Pairing
import com.anyplay.core.PsnLogin
import kotlinx.coroutines.launch
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 配对：和苹果版一样，唯一必须输入的是主机屏幕上的 8 位 PIN。
 * 账号先自动从破解机 FTP 读取（多个用户时点选），读不到才让用户手动填 Account ID。
 */
@Composable
fun PairingDialog(host: DiscoveryHost, onPaired: (RegistHost) -> Unit, onDismiss: () -> Unit) {
    val address = host.hostAddr ?: return
    val scope = rememberCoroutineScope()
    var loadingUsers by remember { mutableStateOf(true) }
    var users by remember { mutableStateOf<List<ConsoleAccounts.LocalUser>>(emptyList()) }
    var chosen by remember { mutableStateOf<ConsoleAccounts.LocalUser?>(null) }
    var manualAccount by remember { mutableStateOf("") }
    val context = androidx.compose.ui.platform.LocalContext.current
    // 登录 PSN 拿到的（或上次保存的）Account ID：PS5 / 没开 FTP 的 PS4 不用再手查
    var psnAccount by remember { mutableStateOf(PsnLogin.saved(context)) }
    var psnLogin by remember { mutableStateOf(false) }
    var pin by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<Int?>(null) }

    LaunchedEffect(address) {
        users = runCatching { ConsoleAccounts.fetchUsers(address) }.getOrDefault(emptyList())
        chosen = users.firstOrNull()
        loadingUsers = false
    }

    fun submit() {
        val account = chosen?.accountId ?: parseAccountId(manualAccount) ?: psnAccount ?: run { error = R.string.pair_bad_account; return }
        val pinValue = pin.takeIf { it.length == 8 }?.toIntOrNull() ?: run { error = R.string.pair_bad_pin; return }
        error = null
        busy = true
        scope.launch {
            try {
                // PS4 第一次配对请求常被拒、同一 PIN 第二次就过（11-13/11-14 实测），失败时自动再试一次
                val regist = try {
                    Pairing.register(address, Pairing.target(host), account, pinValue)
                } catch (e: Pairing.Failed) {
                    kotlinx.coroutines.delay(1500)
                    Pairing.register(address, Pairing.target(host), account, pinValue)
                }
                onPaired(regist)
            } catch (e: Exception) {
                error = R.string.pair_failed
            } finally {
                busy = false
            }
        }
    }

    if (psnLogin) {
        PsnLoginDialog { id ->
            psnLogin = false
            if (id != null) {
                PsnLogin.save(context, id)
                psnAccount = id
                manualAccount = ""
                error = null
            }
        }
    }

    Box(
        Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.6f)).clickable(enabled = !busy, onClick = onDismiss).imePadding(),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            Modifier
                .widthIn(max = 520.dp)
                .padding(20.dp)
                .background(Color(0xFF15151F), RoundedCornerShape(28.dp))
                .glassPanel(RoundedCornerShape(28.dp))
                .clickable(enabled = false) {}
                .verticalScroll(rememberScrollState())
                .padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                LogoMark(size = 36.dp)
                Spacer(Modifier.width(12.dp))
                Text(stringResource(R.string.pair_title, host.hostName ?: address), color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            }

            // 账号
            Text(stringResource(R.string.pair_account), color = Color.White.copy(alpha = 0.7f), fontSize = 14.sp)
            when {
                loadingUsers -> Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(18.dp), color = Color.White, strokeWidth = 2.dp)
                    Spacer(Modifier.width(10.dp))
                    Text(stringResource(R.string.pair_reading_accounts), color = Color.White, fontSize = 15.sp)
                }
                users.isNotEmpty() -> Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    users.forEach { u ->
                        val selected = u == chosen
                        Box(
                            Modifier
                                .background(if (selected) AcColors.accent else Color.White.copy(alpha = 0.08f), RoundedCornerShape(50))
                                .border(1.dp, Color.White.copy(alpha = if (selected) 0.6f else 0.2f), RoundedCornerShape(50))
                                .clickable { chosen = u }
                                .padding(horizontal = 16.dp, vertical = 8.dp),
                        ) { Text(u.name, color = Color.White, fontSize = 15.sp) }
                    }
                }
                else -> {
                    if (psnAccount != null && manualAccount.isEmpty()) {
                        Text(stringResource(R.string.psn_account_ready), color = Color(0xFF30D158), fontSize = 15.sp)
                        OutlinedButton(onClick = { psnLogin = true }, modifier = Modifier.fillMaxWidth()) {
                            Text(stringResource(R.string.psn_login_other))
                        }
                    } else {
                        Text(stringResource(R.string.pair_account_manual_hint), color = Color.White.copy(alpha = 0.6f), fontSize = 13.sp)
                        Button(
                            onClick = { psnLogin = true }, modifier = Modifier.fillMaxWidth(),
                            colors = ButtonDefaults.buttonColors(containerColor = AcColors.accent),
                        ) { Text(stringResource(R.string.psn_login_button)) }
                        OutlinedTextField(
                            manualAccount, { manualAccount = it.trim() }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                            label = { Text(stringResource(R.string.pair_account_id_or_manual)) },
                        )
                    }
                }
            }

            // PIN
            // PS5 的菜单路径和 PS4 不同（苹果版 PairingView 同样分开）
            Text(stringResource(if (Pairing.target(host).isPS5) R.string.pair_pin_hint_ps5 else R.string.pair_pin_hint), color = Color.White.copy(alpha = 0.7f), fontSize = 14.sp)
            OutlinedTextField(
                pin, { v -> pin = v.filter(Char::isDigit).take(8) }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                label = { Text(stringResource(R.string.pair_pin)) },
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                textStyle = androidx.compose.ui.text.TextStyle(fontSize = 24.sp, letterSpacing = 4.sp, color = Color.White),
            )

            error?.let { Text(stringResource(it), color = Color(0xFFFF9F0A), fontSize = 14.sp) }

            Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                OutlinedButton(onClick = onDismiss, enabled = !busy, modifier = Modifier.weight(1f)) { Text(stringResource(R.string.cancel)) }
                Button(
                    onClick = { submit() }, enabled = !busy && !loadingUsers && pin.length == 8, modifier = Modifier.weight(1f),
                    colors = ButtonDefaults.buttonColors(containerColor = AcColors.accent),
                ) {
                    if (busy) CircularProgressIndicator(Modifier.size(18.dp), color = Color.White, strokeWidth = 2.dp)
                    else Text(stringResource(R.string.pair_button))
                }
            }
            Spacer(Modifier.height(2.dp))
        }
    }
}

/** 手动输入的 Account ID：base64（8 字节，和苹果版一样），另外也接受十进制数字（按小端转 8 字节，chiaki 文档的换算方式） */
fun parseAccountId(text: String): ByteArray? {
    val t = text.trim()
    if (t.isEmpty()) return null
    if (t.all(Char::isDigit)) {
        val n = t.toULongOrNull() ?: return null
        return ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(n.toLong()).array()
    }
    return runCatching { Base64.decode(t, Base64.DEFAULT) }.getOrNull()?.takeIf { it.size == 8 }
}
