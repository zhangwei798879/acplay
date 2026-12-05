package com.anyplay.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.text.KeyboardOptions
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.anyplay.R
import com.anyplay.chiaki.DiscoveryHost
import com.anyplay.core.HostProbe
import kotlinx.coroutines.launch

/** 更多 → 手动添加主机：输入 IP，找到后进入配对（首页没自动出现、或在外面经 NAS / VPN 连回家时用） */
@Composable
fun AddHostDialog(onFound: (DiscoveryHost) -> Unit, onDismiss: () -> Unit) {
    var address by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<Int?>(null) }
    val scope = rememberCoroutineScope()

    fun next() {
        val ip = address.trim()
        if (!HostProbe.isValidAddress(ip)) { error = R.string.add_host_bad_address; return }
        error = null
        busy = true
        scope.launch {
            val host = HostProbe.probe(ip)
            busy = false
            if (host != null) onFound(host) else error = R.string.add_host_not_found
        }
    }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text(stringResource(R.string.add_host_manually)) },
        text = {
            Column {
                Text(stringResource(R.string.add_host_hint))
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(
                    address, { address = it.trim(); error = null }, singleLine = true, enabled = !busy,
                    placeholder = { Text("192.168.1.20") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                )
                error?.let { Spacer(Modifier.height(8.dp)); Text(stringResource(it), color = Color(0xFFFF8A80)) }
            }
        },
        confirmButton = {
            TextButton(onClick = ::next, enabled = !busy) {
                Text(stringResource(if (busy) R.string.add_host_searching else R.string.add_host_next))
            }
        },
        dismissButton = { TextButton(onClick = onDismiss, enabled = !busy) { Text(stringResource(R.string.cancel)) } },
    )
}
