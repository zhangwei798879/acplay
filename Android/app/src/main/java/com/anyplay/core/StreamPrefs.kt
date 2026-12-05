package com.anyplay.core

import android.content.Context
import com.anyplay.chiaki.Codec
import com.anyplay.chiaki.ConnectVideoProfile
import com.anyplay.chiaki.VideoFPSPreset
import com.anyplay.chiaki.VideoResolutionPreset

/**
 * 串流画质。默认：PS4 720p（普通 PS4 遥控游玩最高 720p，11-12 店里验证稳定），PS5 1080p；
 * 用户在串流菜单里切换后记住（和苹果版 Preferences.height 一样是全局设置）
 */
object StreamPrefs {
    private fun prefs(context: Context) = context.getSharedPreferences("stream", Context.MODE_PRIVATE)

    fun height(context: Context, ps5: Boolean): Int = prefs(context).getInt("height", if (ps5) 1080 else 720)

    fun setHeight(context: Context, height: Int) = prefs(context).edit().putInt("height", height).apply()

    /** 画面：false = 按比例完整显示（四周黑边），true = 铺满屏幕（裁掉边缘） */
    fun fill(context: Context): Boolean = prefs(context).getBoolean("fill", false)
    fun setFill(context: Context, value: Boolean) = prefs(context).edit().putBoolean("fill", value).apply()

    fun showStats(context: Context): Boolean = prefs(context).getBoolean("stats", true)
    fun setShowStats(context: Context, value: Boolean) = prefs(context).edit().putBoolean("stats", value).apply()

    fun sleepOnExit(context: Context): Boolean = prefs(context).getBoolean("sleepOnExit", false)
    fun setSleepOnExit(context: Context, value: Boolean) = prefs(context).edit().putBoolean("sleepOnExit", value).apply()

    fun profile(height: Int): ConnectVideoProfile = ConnectVideoProfile.preset(
        if (height >= 1080) VideoResolutionPreset.RES_1080P else VideoResolutionPreset.RES_720P,
        VideoFPSPreset.FPS_60, Codec.CODEC_H264,
    )
}
