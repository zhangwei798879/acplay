package com.anyplay.ui

import com.anyplay.core.firmwareVersion
import android.content.res.Configuration
import android.widget.Toast
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.anyplay.R
import com.anyplay.chiaki.DiscoveryHost
import java.util.Calendar

/** 电视盒子（UI_MODE_TYPE_TELEVISION）：大字号、更宽的边距，全程遥控器焦点操作 */
@Composable
fun isTv(): Boolean =
    LocalConfiguration.current.uiMode and Configuration.UI_MODE_TYPE_MASK == Configuration.UI_MODE_TYPE_TELEVISION

/**
 * 首页，对照苹果版 HomeView：标志 + "更多"菜单、问候语、在线主机数、横向主机卡片。
 * 配对、串流、PC 卡片在 P1 后续步骤里接上，现在点卡片只提示。
 */
@Composable
fun HomeScreen(
    hosts: List<DiscoveryHost>,
    firstScanDone: Boolean,
    paired: Set<String> = emptySet(),
    waking: String? = null,
    /** 用户起的名字（主机 MAC → 名字），没有就显示主机上设置的名字 */
    aliases: Map<String, String> = emptyMap(),
    onHostClick: (DiscoveryHost) -> Unit = {},
    onHostLongClick: (DiscoveryHost) -> Unit = {},
    onAddHost: () -> Unit = {},
    onGateway: () -> Unit = {},
    /** 调试：打开就进"背景 → 扫码上传"（--ez openBackgroundUpload true） */
    openBackgroundUpload: Boolean = false,
) {
    val tv = isTv()
    // 平板（最短边 ≥ 600dp）：尺寸、字号用电视那一档，一屏 3 张大卡片（11-15 Tab S8+ 上手机尺寸的卡片只占屏幕中间一小块）；
    // 交互仍是触屏，不走电视的焦点逻辑
    val big = tv || LocalConfiguration.current.smallestScreenWidthDp >= 600
    // 手机横屏（高度很矮）：紧凑排版，一屏放下，不用滑（华为横屏实测卡片被挤到屏幕外；和苹果版 compactPage 同一规则）
    val compact = !tv && androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp < 500
    val context = LocalContext.current
    val todo = { Toast.makeText(context, R.string.coming_soon, Toast.LENGTH_SHORT).show() }

    val gutter = if (big) 64.dp else 24.dp
    var background by remember { mutableStateOf(HomeBackgrounds.load(context)) }
    var backgroundStamp by remember { mutableStateOf(CustomBackground.stamp(context)) }
    var pickingBackground by remember { mutableStateOf(openBackgroundUpload) }
    var showAbout by remember { mutableStateOf(false) }
    if (showAbout) AboutDialog { showAbout = false }
    if (pickingBackground) {
        BackgroundDialog(
            background,
            startUploading = openBackgroundUpload,
            onPick = { background = it; HomeBackgrounds.save(context, it) },
            onCustomSaved = { background = HomeBackgrounds.CUSTOM; backgroundStamp = CustomBackground.stamp(context) },
            onDismiss = { pickingBackground = false },
        )
    }
    Box(Modifier.fillMaxSize()) {
        HomeBackground(background, backgroundStamp)
        Column(
            Modifier
                .fillMaxSize()
                .safeDrawingPadding()
                // 手机横屏高度不够时整页可以上下滚动
                .verticalScroll(rememberScrollState())
                .padding(vertical = if (big) 40.dp else if (compact) 8.dp else 20.dp),
            verticalArrangement = Arrangement.spacedBy(if (big) 40.dp else if (compact) 8.dp else 28.dp),
        ) {
            // 卡片行横向铺满屏幕（滑动到边缘不被硬切），其余内容留页边距
            val side = Modifier.padding(horizontal = gutter)
            Row(side, verticalAlignment = Alignment.CenterVertically) {
                LogoMark(size = if (big) 56.dp else 36.dp)
                Spacer(Modifier.width(16.dp))
                Text("ACPlay", fontSize = if (big) 30.sp else 22.sp, fontWeight = FontWeight.Bold, color = Color.White)
                Spacer(Modifier.weight(1f))
                MoreMenu(onPick = { res ->
                    when (res) {
                        R.string.add_host_manually -> onAddHost()
                        R.string.gateway_title -> onGateway()
                        R.string.background -> pickingBackground = true
                        // 反馈：和苹果版一样引到支持页（页上有邮箱和常见问题）
                        R.string.feedback -> AppLinks.open(context, AppLinks.support(context))
                        R.string.about -> showAbout = true
                        else -> todo()
                    }
                })
            }

            Column(side, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                if (!compact) {
                    Text(stringResource(greetingRes()), fontSize = if (big) 56.sp else 34.sp, fontWeight = FontWeight.Bold, color = Color.White, lineHeight = if (big) 64.sp else 40.sp)
                }
                Text(onlineSummary(hosts, firstScanDone), color = Color.White.copy(alpha = 0.6f), fontSize = if (big) 22.sp else 16.sp)
            }

            if (hosts.isEmpty() && firstScanDone) {
                // "正在查找主机…"已经显示在大标题下面，这里只在找完还没有时给说明
                Text(stringResource(R.string.no_hosts_found), side, color = Color.White.copy(alpha = 0.6f), fontSize = if (big) 20.sp else 15.sp)
            }

            // 电视上卡片宽度按屏幕算，正好排下 3 张（11-12 店里 TCL 上第三张被切一截，看着像溢出）；
            // 主机多于 3 台时才会露出下一张的边，提示可以往右翻
            BoxWithConstraints(Modifier.fillMaxWidth()) {
                val spacing = if (big) 40.dp else 20.dp
                val third = (maxWidth - gutter * 2 - spacing * 2) / 3
                // 电视最宽 380dp；平板屏幕宽（Tab S8+ 约 1800dp）放宽到 520dp，高度按比例，不然下半屏空着
                val cardWidth = if (tv) minOf(380.dp, third) else if (big) minOf(520.dp, third) else 280.dp
                val cardHeight = if (tv) 220.dp else if (big) maxOf(220.dp, cardWidth * 0.6f) else if (compact) 128.dp else 170.dp
                LazyRow(
                    // 主机不到一屏时整体居中（用户 11-12 建议）
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(spacing, Alignment.CenterHorizontally),
                    // 卡片获得焦点会放大 6%，四周留出余量，免得被裁掉
                    contentPadding = PaddingValues(vertical = if (compact) 6.dp else 16.dp, horizontal = gutter),
                ) {
                    items(hosts, key = { it.hostId ?: it.hostAddr ?: it.hashCode().toString() }) { host ->
                        HostCard(
                            host, big, cardWidth, cardHeight,
                            paired = host.hostId?.uppercase() in paired,
                            waking = waking != null && waking == host.hostId,
                            name = host.hostId?.uppercase()?.let { aliases[it] },
                            onClick = { onHostClick(host) },
                            onLongClick = { onHostLongClick(host) },
                        )
                    }
                }
            }
        }
    }
}

private fun greetingRes(): Int = when (Calendar.getInstance().get(Calendar.HOUR_OF_DAY)) {
    in 5..11 -> R.string.greeting_morning
    in 12..17 -> R.string.greeting_afternoon
    else -> R.string.greeting_evening
}

@Composable
private fun onlineSummary(hosts: List<DiscoveryHost>, firstScanDone: Boolean): String {
    val online = hosts.count { it.state == DiscoveryHost.State.READY }
    return when {
        online > 0 -> pluralStringResource(R.plurals.hosts_online, online, online)
        firstScanDone -> stringResource(R.string.no_hosts_online)
        else -> stringResource(R.string.looking_for_hosts)
    }
}

@Composable
private fun MoreMenu(onPick: (Int) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        Row(
            Modifier
                .glassPanel(CircleShape)
                .clickable { open = true }
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Filled.MoreVert, contentDescription = null, tint = Color.White, modifier = Modifier.size(20.dp))
            Spacer(Modifier.width(6.dp))
            Text(stringResource(R.string.more), color = Color.White)
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            // 12-11：添加电脑、手柄测试安卓版还没做，先不显示（留到后续版本）
            listOf(R.string.add_host_manually, R.string.gateway_title, R.string.background, R.string.feedback, R.string.about).forEach { res ->
                DropdownMenuItem(text = { Text(stringResource(res)) }, onClick = { open = false; onPick(res) })
            }
        }
    }
}

/**
 * 主机卡片：玻璃底；选中（遥控焦点 / 鼠标悬停）时放大、加白边，按下时略缩。
 * 和苹果版 GlassCardButtonStyle 一致，只是不加投影：安卓的投影会透过半透明卡片显示成一块浅色矩形
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun HostCard(host: DiscoveryHost, tv: Boolean, width: androidx.compose.ui.unit.Dp, height: androidx.compose.ui.unit.Dp, paired: Boolean, waking: Boolean, name: String?, onClick: () -> Unit, onLongClick: () -> Unit) {
    val interaction = remember { MutableInteractionSource() }
    val focused by interaction.collectIsFocusedAsState()
    val hovered by interaction.collectIsHoveredAsState()
    val pressed by interaction.collectIsPressedAsState()
    val lifted = focused || hovered
    val scale by animateFloatAsState(
        if (pressed) 0.97f else if (lifted) 1.06f else 1f,
        spring(dampingRatio = 0.75f, stiffness = 400f), label = "cardScale",
    )
    val shape = RoundedCornerShape(28.dp)
    val (stateColor, stateText) = when (host.state) {
        DiscoveryHost.State.READY -> AcColors.online to R.string.state_online
        DiscoveryHost.State.STANDBY -> AcColors.standby to R.string.state_standby
        else -> AcColors.offline to R.string.state_unknown
    }
    Column(
        Modifier
            .scale(scale)
            .width(width)
            .height(height)
            .glassPanel(shape)
            .border(2.dp, Color.White.copy(alpha = if (lifted) 0.55f else 0f), shape)
            .combinedClickable(interactionSource = interaction, indication = null, onClick = onClick, onLongClick = onLongClick)
            .alpha(if (host.state == DiscoveryHost.State.UNKNOWN) 0.6f else 1f)
            .padding(if (tv) 28.dp else if (height < 150.dp) 16.dp else 20.dp),
        verticalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            name ?: host.hostName ?: host.hostAddr ?: "",
            color = Color.White, fontSize = if (tv) 30.sp else 22.sp, fontWeight = FontWeight.Bold,
            maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        // 名字下面一行：主机 IP · 固件版本（玩家挑机器时看固件）
        val detail = listOfNotNull(
            host.hostAddr,
            host.firmwareVersion?.let { stringResource(R.string.card_firmware, it) },
        ).joinToString(" · ")
        if (detail.isNotEmpty()) {
            Text(detail, color = Color.White.copy(alpha = 0.6f), fontSize = if (tv) 18.sp else 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                StatusDot(stateColor, pulsing = host.state == DiscoveryHost.State.READY)
                Spacer(Modifier.width(10.dp))
                Text(stringResource(stateText), color = Color.White.copy(alpha = 0.85f), fontSize = if (tv) 20.sp else 15.sp)
            }
            val hint = when {
                waking -> R.string.waking
                !paired -> R.string.not_paired_press_to_pair
                host.state == DiscoveryHost.State.STANDBY -> R.string.paired_press_to_wake
                else -> R.string.paired_press_to_play
            }
            Text(stringResource(hint), color = Color.White.copy(alpha = 0.55f), fontSize = if (tv) 18.sp else 13.sp)
        }
    }
}
