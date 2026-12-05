package com.anyplay.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import com.anyplay.R
import com.anyplay.core.Gateway
import com.anyplay.core.GatewayConfig
import kotlinx.coroutines.launch

/** 更多 → 远程连接：填家里 NAS 网关的地址和口令，测一下能不能连上（和苹果版 GatewayView 一致） */
@Composable
fun GatewayDialog(incoming: GatewayConfig? = null, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val saved = remember { GatewayConfig.load(context) }
    var hasSaved by remember { mutableStateOf(saved != null) }
    var showQr by remember { mutableStateOf(false) }
    // 电视没有摄像头，不显示"扫码添加"
    val hasCamera = remember { context.packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY) }
    var address by remember { mutableStateOf(saved?.address ?: "") }
    var token by remember { mutableStateOf(saved?.token ?: "") }
    var status by remember { mutableStateOf<Pair<Int, Boolean>?>(null) }
    var busy by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    /** fromScan：扫码来的地址口令一定对，现在连不上（不在家、没开 Tailscale）也先存下，网络通了就能用（11-16 用户决定） */
    fun save(closeOnSuccess: Boolean = false, fromScan: Boolean = false) {
        val config = GatewayConfig(address.trim(), token.trim())
        busy = true
        scope.launch {
            status = try {
                Gateway.ping(config)
                GatewayConfig.save(context, config)
                hasSaved = true
                if (closeOnSuccess) { busy = false; onDismiss(); return@launch }
                R.string.gateway_ok to false
            } catch (e: Gateway.Unauthorized) {
                R.string.gateway_bad_token to true
            } catch (e: Exception) {
                if (fromScan) {
                    GatewayConfig.save(context, config)
                    hasSaved = true
                    R.string.gateway_saved_offline to true
                } else R.string.gateway_unreachable to true
            }
            busy = false
        }
    }

    fun discover() {
        busy = true
        status = R.string.gateway_finding to false
        scope.launch {
            val found = com.anyplay.core.GatewayDiscovery.find()
            busy = false
            if (found == null) {
                status = R.string.gateway_not_found to true
            } else {
                address = found.address
                token = found.token
                save()
            }
        }
    }

    // 扫码添加：扫另一台已连上设备上的二维码（acplay://gateway?…），填好并测试保存。
    // 不自动关窗口，留着显示"已连上网关，已保存"（11-16 用户：扫完窗口直接关了，不知道成没成功）
    val scanner = androidx.activity.compose.rememberLauncherForActivityResult(com.journeyapps.barcodescanner.ScanContract()) { result ->
        val text = result.contents ?: return@rememberLauncherForActivityResult
        val config = GatewayConfig.fromShareLink(text)
        if (config == null) { status = R.string.gateway_qr_invalid to true; return@rememberLauncherForActivityResult }
        address = config.address
        token = config.token
        save(fromScan = true)
    }

    // 相机 App 打开 acplay://gateway 链接进来：直接填好并测试保存
    androidx.compose.runtime.LaunchedEffect(incoming) {
        if (incoming != null) { address = incoming.address; token = incoming.token; save(fromScan = true) }
    }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text(stringResource(R.string.gateway_title)) },
        text = {
            Column {
                Text(stringResource(R.string.gateway_hint))
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(address, { address = it }, singleLine = true, enabled = !busy,
                    placeholder = { Text("192.168.1.20:9310") })
                Spacer(Modifier.height(8.dp))
                OutlinedTextField(token, { token = it }, singleLine = true, enabled = !busy,
                    placeholder = { Text(stringResource(R.string.gateway_token)) },
                    visualTransformation = PasswordVisualTransformation())
                status?.let { (res, error) ->
                    Spacer(Modifier.height(8.dp))
                    Text(stringResource(res), color = if (error) Color(0xFFFF8A80) else Color(0xFF7CE38B))
                }
                Spacer(Modifier.height(8.dp))
                // 远程直连总开关（V0）：关掉就回到只用局域网 / Tailscale / 端口转发
                var direct by remember { mutableStateOf(com.anyplay.core.RemoteDirect.enabled) }
                Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(stringResource(R.string.gateway_direct))
                        Text(stringResource(R.string.gateway_direct_hint), fontSize = 12.sp, color = Color.White.copy(alpha = 0.6f))
                    }
                    androidx.compose.material3.Switch(checked = direct, onCheckedChange = {
                        direct = it
                        com.anyplay.core.RemoteDirect.set(context, it)
                    })
                }
                Spacer(Modifier.height(8.dp))
                Row {
                    if (hasCamera) {
                        TextButton(onClick = {
                            scanner.launch(com.journeyapps.barcodescanner.ScanOptions()
                                .setDesiredBarcodeFormats(com.journeyapps.barcodescanner.ScanOptions.QR_CODE)
                                .setPrompt(context.getString(R.string.gateway_scan_prompt))
                                .setBeepEnabled(false)
                                .setOrientationLocked(false))
                        }, enabled = !busy) { Text(stringResource(R.string.gateway_scan)) }
                    }
                    if (hasSaved) {
                        TextButton(onClick = { showQr = !showQr }, enabled = !busy) {
                            Text(stringResource(if (showQr) R.string.gateway_hide_qr else R.string.gateway_show_qr))
                        }
                    }
                }
                if (showQr) {
                    val link = remember(hasSaved) { GatewayConfig.load(context)?.shareLink }
                    val bitmap = remember(link) {
                        link?.let { runCatching {
                            com.journeyapps.barcodescanner.BarcodeEncoder()
                                .encodeBitmap(it, com.google.zxing.BarcodeFormat.QR_CODE, 640, 640).asImageBitmap()
                        }.getOrNull() }
                    }
                    bitmap?.let {
                        androidx.compose.foundation.Image(it, contentDescription = null,
                            modifier = Modifier.size(220.dp).background(Color.White).padding(8.dp))
                    }
                    Text(stringResource(R.string.gateway_qr_hint), fontSize = 13.sp, color = Color.White.copy(alpha = 0.7f))
                }
            }
        },
        confirmButton = {
            Row {
                TextButton(onClick = ::discover, enabled = !busy) { Text(stringResource(R.string.gateway_find)) }
                if (hasSaved) {
                    TextButton(onClick = { GatewayConfig.save(context, null); hasSaved = false; onDismiss() }, enabled = !busy) {
                        Text(stringResource(R.string.gateway_off))
                    }
                }
                TextButton(onClick = ::save, enabled = !busy && address.isNotBlank() && token.isNotBlank()) {
                    Text(stringResource(if (busy) R.string.gateway_testing else R.string.gateway_save))
                }
            }
        },
        // "完成"：填了新地址/口令就先测试保存、成功再关（11-16 用户填完直接点完成，以为保存了，其实没存）
        dismissButton = {
            TextButton(onClick = {
                val changed = address.trim() != (saved?.address ?: "") || token.trim() != (saved?.token ?: "")
                if (changed && address.isNotBlank() && token.isNotBlank()) save(closeOnSuccess = true) else onDismiss()
            }, enabled = !busy) { Text(stringResource(R.string.done)) }
        },
    )
}
