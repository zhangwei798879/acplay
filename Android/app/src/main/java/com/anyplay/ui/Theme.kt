package com.anyplay.ui

import android.provider.Settings
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlin.math.max

/**
 * 界面风格"暗色流光"，和苹果版 App/Shared/UI/Theme.swift 同一套颜色和坐标：
 * 深色底 + 缓慢流动的紫蓝光斑，主机卡是半透明玻璃，Logo 是"C 环 + 播放键"。
 */
object AcColors {
    val purple = Color(0xFF7A4BFF)
    val blue = Color(0xFF3A5BFF)
    val cyan = Color(0xFF18B6E8)
    val base = Color(0xFF07070D)
    /** 按钮、开关、高亮的强调色 */
    val accent = Color(0xFF6B7BFF)
    val online = Color(0xFF34C759)
    val standby = Color(0xFFFF9F0A)
    val offline = Color(0xFF8E8E93)
}

/**
 * 电视界面按 720dp 高设计。有的电视（11-12 店里 TCL：4K 屏按 1080p、密度 320）可用高度只有 540dp，
 * 卡片会被切掉——这时整体缩小 dp，让界面在任何电视上看起来一样大
 */
private const val TV_DESIGN_HEIGHT_DP = 720f

@Composable
fun AcplayTheme(content: @Composable () -> Unit) {
    val config = androidx.compose.ui.platform.LocalConfiguration.current
    val tv = config.uiMode and android.content.res.Configuration.UI_MODE_TYPE_MASK == android.content.res.Configuration.UI_MODE_TYPE_TELEVISION
    val base = androidx.compose.ui.platform.LocalDensity.current
    val density = if (tv && config.screenHeightDp in 1 until TV_DESIGN_HEIGHT_DP.toInt())
        androidx.compose.ui.unit.Density(base.density * config.screenHeightDp / TV_DESIGN_HEIGHT_DP, base.fontScale)
    else base
    androidx.compose.runtime.CompositionLocalProvider(androidx.compose.ui.platform.LocalDensity provides density) {
        MaterialTheme(
            colorScheme = darkColorScheme(
                primary = AcColors.accent,
                background = AcColors.base,
                surface = Color(0xFF15151F),
            ),
            content = content,
        )
    }
}

/** 系统开了"移除动画"（开发者选项或无障碍）时，背景和状态灯都静止 */
@Composable
fun rememberReduceMotion(): Boolean {
    val context = LocalContext.current
    return remember {
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    }
}

@Composable
private fun drift(animated: Boolean, seconds: Int): State<Float> {
    if (!animated) return remember { mutableFloatStateOf(0f) }
    val transition = rememberInfiniteTransition(label = "aurora")
    return transition.animateFloat(
        initialValue = 0f, targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(seconds * 1000, easing = FastOutSlowInEasing), RepeatMode.Reverse),
        label = "drift$seconds",
    )
}

/**
 * 首页背景：三团柔光各自以 22/26/30 秒的周期来回漂移，光斑之间用"滤色"叠亮（和苹果版一致）。
 * 直接画在窗口上（底色先画，滤色和底色混合），不开离屏层，少一遍整屏绘制。
 * 试过"每团光单独成层只挪位置"更省，但滤色就只和透明层混合，画面明显变暗，没采用。
 * 模拟器（SwiftShader 软件渲染）上很卡，不代表真机；N1 等弱 GPU 盒子实测后再决定要不要在电视上改静止。
 * 串流时由调用方移除；弹出页用 animated = false 的静止版本
 */
@Composable
fun AuroraBackground(modifier: Modifier = Modifier, animated: Boolean = true) {
    val move = animated && !rememberReduceMotion()
    val a = drift(move, 22)
    val b = drift(move, 26)
    val c = drift(move, 30)
    Canvas(modifier.fillMaxSize()) {
        val s = max(size.width, size.height)
        drawRect(AcColors.base)
        blob(AcColors.purple, s * 0.95f, 0.75f, lerp(-0.32f, 0.12f, a.value) * s, lerp(-0.28f, 0.02f, a.value) * s)
        blob(AcColors.blue, s * 0.85f, 0.7f, lerp(0.38f, -0.02f, b.value) * s, lerp(0.02f, -0.2f, b.value) * s)
        blob(AcColors.cyan, s * 0.7f, 0.4f, lerp(0.05f, -0.25f, c.value) * s, lerp(0.4f, 0.12f, c.value) * s)
        // 下沉暗角：卡片所在的下半部分更暗，字更清楚
        drawRect(Brush.verticalGradient(0.5f to Color.Transparent, 1f to Color.Black.copy(alpha = 0.55f)))
    }
}

private fun lerp(from: Float, to: Float, t: Float) = from + (to - from) * t

/** 一团柔光；offset 相对画面中心，和 SwiftUI 的 .offset 一致 */
private fun DrawScope.blob(color: Color, diameter: Float, opacity: Float, dx: Float, dy: Float) {
    val center = Offset(size.width / 2 + dx, size.height / 2 + dy)
    drawCircle(
        brush = Brush.radialGradient(listOf(color.copy(alpha = opacity), color.copy(alpha = 0f)), center, diameter / 2),
        radius = diameter / 2, center = center, blendMode = BlendMode.Screen,
    )
}

/**
 * 半透明玻璃底。安卓没有便宜的背景模糊（12 以下没有，12 起也很耗电），
 * 用半透明白底 + 左上亮右下暗的细描边模拟，和苹果版的旧系统退路一致
 */
fun Modifier.glassPanel(shape: Shape = RoundedCornerShape(24.dp)): Modifier =
    this.clip(shape)
        .background(Color.White.copy(alpha = 0.08f), shape)
        .border(1.dp, Brush.linearGradient(listOf(Color.White.copy(alpha = 0.35f), Color.White.copy(alpha = 0.06f))), shape)

/** App 标志：紫蓝渐变圆角方块上，一个开口圆环（C）包住播放三角，缺口处一个圆点。坐标按 1024 画布 */
@Composable
fun LogoMark(size: Dp = 44.dp, rounded: Boolean = true) {
    Box(Modifier.size(size).clip(RoundedCornerShape(if (rounded) size * 0.2227f else 0.dp))) {
        Canvas(Modifier.fillMaxSize()) {
            val u = this.size.width / 1024f
            drawRect(Brush.linearGradient(listOf(AcColors.purple, AcColors.blue, AcColors.cyan), Offset.Zero, Offset(this.size.width, this.size.height)))
            drawRect(Brush.verticalGradient(0f to Color.White.copy(alpha = 0.35f), 0.5f to Color.Transparent))
            // 圆环：缺口朝右，从 36° 顺时针画到 324°
            drawArc(
                brush = Brush.linearGradient(listOf(Color(0xFFB9F3FF), Color.White), Offset(212 * u, 212 * u), Offset(812 * u, 812 * u)),
                startAngle = 36f, sweepAngle = 288f, useCenter = false,
                topLeft = Offset(212 * u, 212 * u), size = Size(600 * u, 600 * u),
                style = Stroke(width = 84 * u, cap = StrokeCap.Round),
            )
            val triangle = Path().apply {
                moveTo(440 * u, 370 * u); lineTo(676 * u, 512 * u); lineTo(440 * u, 654 * u); close()
            }
            drawPath(triangle, Color.White)
            drawPath(triangle, Color.White, style = Stroke(width = 44 * u, join = StrokeJoin.Round))
            drawCircle(Color.White, radius = 40 * u, center = Offset(800 * u, 512 * u))
        }
    }
}

/** 主机状态灯；"已开机"时外圈一圈圈向外扩散，像呼吸 */
@Composable
fun StatusDot(color: Color, pulsing: Boolean = false) {
    val animate = pulsing && !rememberReduceMotion()
    val pulse = if (animate) {
        rememberInfiniteTransition(label = "pulse").animateFloat(
            0f, 1f, infiniteRepeatable(tween(1800, easing = LinearEasing), RepeatMode.Restart), label = "pulse",
        )
    } else remember { mutableFloatStateOf(0f) }
    Canvas(Modifier.size(14.dp)) {
        val r = size.minDimension / 2
        if (animate) {
            drawCircle(color.copy(alpha = 0.8f * (1 - pulse.value)), radius = r * (1 + 1.4f * pulse.value), style = Stroke(2.dp.toPx()))
        }
        drawCircle(color, radius = r)
    }
}
