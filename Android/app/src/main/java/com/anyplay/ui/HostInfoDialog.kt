package com.anyplay.ui

import com.anyplay.core.firmwareVersion
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.text.selection.SelectionContainer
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.anyplay.R
import com.anyplay.chiaki.DiscoveryHost
import com.anyplay.core.SavedHost

/**
 * 长按已配对的主机卡片 → 主机信息（和苹果版"主机信息"一致）：认机器、排查问题要看的信息，
 * 以及重命名、删除配对。顾客找客服时最常被问"主机 IP 是多少"，放在这里随手能看到。
 */
@Composable
fun HostInfoDialog(
    saved: SavedHost,
    discovered: DiscoveryHost,
    onRename: () -> Unit,
    onUnpair: () -> Unit,
    onDismiss: () -> Unit,
) {
    var confirmUnpair by remember { mutableStateOf(false) }
    val status = when (discovered.state) {
        DiscoveryHost.State.READY -> R.string.state_online
        DiscoveryHost.State.STANDBY -> R.string.state_standby
        else -> R.string.state_unknown
    }
    val firmware = discovered.firmwareVersion

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(saved.alias ?: discovered.hostName ?: saved.nickname) },
        text = {
            SelectionContainer {
                Column {
                    if (saved.alias != null) InfoRow(stringResource(R.string.info_console_name), discovered.hostName ?: saved.nickname)
                    InfoRow(stringResource(R.string.info_model), if (saved.ps5) "PS5" else "PS4")
                    firmware?.let { InfoRow(stringResource(R.string.info_firmware), it) }
                    InfoRow(stringResource(R.string.info_ip), saved.address)
                    InfoRow(stringResource(R.string.info_status), stringResource(status))
                    discovered.runningAppName?.takeIf { it.isNotBlank() }?.let { InfoRow(stringResource(R.string.info_running), it) }
                    if (confirmUnpair) {
                        Spacer(Modifier.height(12.dp))
                        Text(stringResource(R.string.info_unpair_confirm), color = Color(0xFFFF8A80))
                    }
                }
            }
        },
        confirmButton = {
            Row {
                TextButton(onClick = { if (confirmUnpair) onUnpair() else confirmUnpair = true }) {
                    Text(stringResource(if (confirmUnpair) R.string.info_unpair_yes else R.string.info_unpair), color = Color(0xFFFF8A80))
                }
                TextButton(onClick = onRename) { Text(stringResource(R.string.rename_title)) }
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } },
    )
}

@Composable
private fun InfoRow(title: String, value: String) {
    Row(Modifier.padding(vertical = 4.dp)) {
        Text(title, color = Color.White.copy(alpha = 0.6f), modifier = Modifier.width(96.dp))
        Text(value)
    }
}

