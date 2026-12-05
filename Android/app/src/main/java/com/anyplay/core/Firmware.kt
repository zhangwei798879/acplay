package com.anyplay.core

import com.anyplay.chiaki.DiscoveryHost

/** 发现回应里的系统版本 "09008031" → "9.00"，"13020001" → "13.02"（玩家很关心固件版本） */
val DiscoveryHost.firmwareVersion: String?
    get() = systemVersion?.takeIf { it.length >= 4 }?.let { v ->
        v.take(2).toIntOrNull()?.let { "$it.${v.substring(2, 4)}" }
    }
