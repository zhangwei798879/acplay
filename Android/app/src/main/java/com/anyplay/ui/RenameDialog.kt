package com.anyplay.ui

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import com.anyplay.R

/** 长按主机卡片改名：只改这台设备上显示的名字，不影响主机；"恢复"= 跟主机上设置的名字 */
@Composable
fun RenameDialog(current: String, onSave: (String) -> Unit, onReset: () -> Unit, onDismiss: () -> Unit) {
    var text by remember { mutableStateOf(current) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.rename_title)) },
        text = {
            OutlinedTextField(text, { text = it }, singleLine = true, supportingText = { Text(stringResource(R.string.rename_hint)) })
        },
        confirmButton = { TextButton(onClick = { onSave(text) }) { Text(stringResource(R.string.rename_save)) } },
        dismissButton = { TextButton(onClick = onReset) { Text(stringResource(R.string.rename_reset)) } },
    )
}
