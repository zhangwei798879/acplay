package com.anyplay.ui

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.graphics.drawable.AnimatedImageDrawable
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.view.Surface
import android.view.TextureView
import android.widget.ImageView
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.anyplay.R
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream

/**
 * 首页背景（11-19，和苹果版 BackgroundViews.swift 一致）：默认"流光"，或内置的 4K 画面
 * （开源动画 Sol Levante / Sintel 的单帧，署名见选择页底部和 Design/backgrounds/SOURCES.md），
 * 或用户自己的图片 / GIF / 视频（第 2 阶段，11-20）。
 * 内置图片和苹果版共用 App/Shared/Resources/Backgrounds（build.gradle.kts 把它加进 assets）。选择存在本机。
 */
object HomeBackgrounds {
    const val AURORA = "aurora"
    const val CUSTOM = "custom"

    /** 顺序即选择页顺序；文件是 assets 里的 bg-<id>.jpg（3840×2160）和 bg-<id>-thumb.jpg */
    val builtIn = listOf(
        "stone-orb" to R.string.bg_stone_orb, "volcano" to R.string.bg_volcano, "planet-rise" to R.string.bg_planet_rise,
        "sunset-branches" to R.string.bg_sunset_branches, "cosmos" to R.string.bg_cosmos, "sky-bird" to R.string.bg_sky_bird,
        "sunset-tower" to R.string.bg_sunset_tower, "city" to R.string.bg_city, "cliff" to R.string.bg_cliff, "ruins" to R.string.bg_ruins,
    )

    private fun prefs(context: Context) = context.getSharedPreferences("ui", Context.MODE_PRIVATE)
    fun load(context: Context): String = prefs(context).getString("background", AURORA) ?: AURORA
    fun save(context: Context, id: String) = prefs(context).edit().putString("background", id).apply()

    /** 按长边缩小解码：电视盒子内存小，4K 原图解出来要 33 MB */
    fun decode(open: () -> InputStream, maxSide: Int): Bitmap? = runCatching {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        open().use { BitmapFactory.decodeStream(it, null, bounds) }
        var sample = 1
        while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= maxSide) sample *= 2
        val options = BitmapFactory.Options().apply { inSampleSize = sample; inPreferredConfig = Bitmap.Config.RGB_565 }
        open().use { BitmapFactory.decodeStream(it, null, options) }
    }.getOrNull()

    fun decodeAsset(context: Context, name: String, maxSide: Int) = decode({ context.assets.open(name) }, maxSide)

    fun screenSide(context: Context) = context.resources.displayMetrics.let { maxOf(it.widthPixels, it.heightPixels) }
}

/**
 * 用户自己的背景：只留一份，存在 files/backgrounds/custom.<扩展名>。图片缩到长边 3840 转 JPEG；
 * GIF、视频原样保存（视频静音循环）。第 3 阶段的扫码上传也存到这里
 */
object CustomBackground {
    enum class Kind { IMAGE, GIF, VIDEO }

    class TooLarge : Exception()
    class Unsupported : Exception()

    const val MAX_BYTES = 50L * 1024 * 1024

    private fun dir(context: Context) = File(context.filesDir, "backgrounds")

    fun current(context: Context): Pair<File, Kind>? {
        val file = dir(context).listFiles()?.firstOrNull { it.name.startsWith("custom.") } ?: return null
        return file to when (file.extension.lowercase()) {
            "jpg" -> Kind.IMAGE
            "gif" -> Kind.GIF
            else -> Kind.VIDEO
        }
    }

    fun stamp(context: Context): Long = context.getSharedPreferences("ui", Context.MODE_PRIVATE).getLong("backgroundStamp", 0)

    /** 从系统相册 / 文件选择器给的 Uri 存一份（替换旧的）；只在 IO 线程调用 */
    fun save(context: Context, uri: Uri) {
        val resolver = context.contentResolver
        // 文件管理器给的 Uri 有时没有类型，按扩展名补
        val mime = resolver.getType(uri)
            ?: android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(uri.lastPathSegment?.substringAfterLast('.', "")?.lowercase())
            ?: ""
        val size = resolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else -1L
        } ?: -1L
        if (size > MAX_BYTES) throw TooLarge()
        val dir = dir(context).apply { mkdirs() }
        val incoming: File = when {
            mime == "image/gif" -> File(dir, "incoming.gif").also { copy(resolver.openInputStream(uri), it) }
            mime.startsWith("video/") -> {
                val ext = when (mime) { "video/quicktime" -> "mov"; "video/webm" -> "webm"; "video/3gpp" -> "3gp"; else -> "mp4" }
                File(dir, "incoming.$ext").also { copy(resolver.openInputStream(uri), it) }
            }
            mime.startsWith("image/") -> File(dir, "incoming.jpg").also { writeJpeg(context, uri, it) }
            else -> throw Unsupported()
        }
        if (incoming.length() > MAX_BYTES) { incoming.delete(); throw TooLarge() }
        dir.listFiles()?.filter { it.name.startsWith("custom.") }?.forEach { it.delete() }
        if (!incoming.renameTo(File(dir, "custom.${incoming.extension}"))) throw Unsupported()
        context.getSharedPreferences("ui", Context.MODE_PRIVATE).edit()
            .putLong("backgroundStamp", System.currentTimeMillis()).putString("background", HomeBackgrounds.CUSTOM).apply()
    }

    private fun copy(input: InputStream?, target: File) {
        input ?: throw Unsupported()
        input.use { src -> FileOutputStream(target).use { dst -> src.copyTo(dst) } }
    }

    /** 图片转 JPEG：安卓 9+ 用 ImageDecoder（会按照片的方向旋转），更老的系统用 BitmapFactory */
    private fun writeJpeg(context: Context, uri: Uri, target: File) {
        val bitmap: Bitmap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, uri)) { decoder, info, _ ->
                val side = maxOf(info.size.width, info.size.height)
                if (side > 3840) decoder.setTargetSize(info.size.width * 3840 / side, info.size.height * 3840 / side)
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }
        } else {
            HomeBackgrounds.decode({ context.contentResolver.openInputStream(uri) ?: throw Unsupported() }, 3840) ?: throw Unsupported()
        }
        FileOutputStream(target).use { bitmap.compress(Bitmap.CompressFormat.JPEG, 88, it) }
    }

    /** 选择页上的缩略图：图片 / GIF 取第一帧，视频取开头一帧 */
    fun thumb(file: File, kind: Kind): Bitmap? = when (kind) {
        Kind.IMAGE, Kind.GIF -> HomeBackgrounds.decode({ file.inputStream() }, 512)
        Kind.VIDEO -> runCatching {
            MediaMetadataRetriever().run {
                try { setDataSource(file.path); getFrameAtTime(0) } finally { release() }
            }
        }.getOrNull()
    }
}

/** 首页背景：流光、图片、GIF 或视频；上面加压暗渐变，标题和主机卡上的字要看得清 */
@Composable
fun HomeBackground(choice: String, stamp: Long) {
    val context = LocalContext.current
    if (choice == HomeBackgrounds.AURORA) { AuroraBackground(); return }
    val custom = if (choice == HomeBackgrounds.CUSTOM) remember(stamp) { CustomBackground.current(context) } else null
    if (choice == HomeBackgrounds.CUSTOM && custom == null) { AuroraBackground(); return }
    Box(Modifier.fillMaxSize().background(AcColors.base)) {
        key(choice, stamp) {
            when (custom?.second) {
                CustomBackground.Kind.GIF -> AnimatedGif(custom.first)
                CustomBackground.Kind.VIDEO -> LoopingVideo(custom.first)
                else -> {
                    val image by produceState<ImageBitmap?>(null, choice, stamp) {
                        value = withContext(Dispatchers.IO) {
                            val side = HomeBackgrounds.screenSide(context)
                            val bitmap = if (custom != null) HomeBackgrounds.decode({ custom.first.inputStream() }, side)
                            else HomeBackgrounds.decodeAsset(context, "bg-$choice.jpg", side)
                            bitmap?.asImageBitmap()
                        }
                    }
                    image?.let { Image(it, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
                }
            }
        }
        Box(
            Modifier.fillMaxSize().background(
                Brush.verticalGradient(0f to Color.Black.copy(alpha = 0.5f), 0.35f to Color.Black.copy(alpha = 0.2f), 1f to Color.Black.copy(alpha = 0.7f))
            )
        )
    }
}

/** GIF：安卓 9+ 用系统的动画解码（AnimatedImageDrawable）；更老的系统（店里 Android 6 小米电视）只显示第一帧 */
@Composable
private fun AnimatedGif(file: File) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
        val context = LocalContext.current
        val first by produceState<ImageBitmap?>(null, file) {
            value = withContext(Dispatchers.IO) { HomeBackgrounds.decode({ file.inputStream() }, HomeBackgrounds.screenSide(context))?.asImageBitmap() }
        }
        first?.let { Image(it, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
        return
    }
    AndroidView(
        factory = { ctx ->
            ImageView(ctx).apply {
                scaleType = ImageView.ScaleType.CENTER_CROP
                runCatching {
                    val drawable = ImageDecoder.decodeDrawable(ImageDecoder.createSource(file))
                    setImageDrawable(drawable)
                    (drawable as? AnimatedImageDrawable)?.start()
                }
            }
        },
        onRelease = { (it.drawable as? AnimatedImageDrawable)?.stop() },
        modifier = Modifier.fillMaxSize(),
    )
}

/** 视频：系统 MediaPlayer 静音循环，画在 TextureView 上按比例铺满裁切 */
@Composable
private fun LoopingVideo(file: File) {
    val player = remember(file) { MediaPlayer() }
    DisposableEffect(player) { onDispose { runCatching { player.release() } } }
    AndroidView(
        factory = { ctx ->
            TextureView(ctx).apply {
                surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                    override fun onSurfaceTextureAvailable(texture: SurfaceTexture, width: Int, height: Int) {
                        runCatching {
                            player.setSurface(Surface(texture))
                            player.setDataSource(file.path)
                            player.isLooping = true
                            player.setVolume(0f, 0f)
                            player.setOnPreparedListener { mp -> crop(this@apply, mp.videoWidth, mp.videoHeight); mp.start() }
                            player.prepareAsync()
                        }
                    }
                    override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, width: Int, height: Int) {
                        runCatching { crop(this@apply, player.videoWidth, player.videoHeight) }
                    }
                    override fun onSurfaceTextureDestroyed(texture: SurfaceTexture) = true
                    override fun onSurfaceTextureUpdated(texture: SurfaceTexture) {}
                }
            }
        },
        modifier = Modifier.fillMaxSize(),
    )
}

/** TextureView 默认把视频拉伸到整个视图；按"铺满、居中、多出的裁掉"算缩放 */
private fun crop(view: TextureView, videoWidth: Int, videoHeight: Int) {
    if (videoWidth <= 0 || videoHeight <= 0 || view.width == 0 || view.height == 0) return
    val vw = view.width.toFloat()
    val vh = view.height.toFloat()
    val scale = maxOf(vw / videoWidth, vh / videoHeight)
    val matrix = Matrix().apply {
        setScale(videoWidth * scale / vw, videoHeight * scale / vh, vw / 2, vh / 2)
    }
    view.setTransform(matrix)
}

/** 选背景（首页"更多"→"背景"）：点一下立即生效。手机、平板可以从系统相册选自己的图片、GIF、视频；电视第 3 阶段改为扫码上传 */
@Composable
fun BackgroundDialog(current: String, startUploading: Boolean = false, onPick: (String) -> Unit, onCustomSaved: () -> Unit, onDismiss: () -> Unit) {
    val tv = isTv()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var saving by remember { mutableStateOf(false) }
    var uploading by remember { mutableStateOf(startUploading) }
    var stamp by remember { mutableStateOf(CustomBackground.stamp(context)) }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        saving = true
        scope.launch {
            val error = withContext(Dispatchers.IO) {
                try { CustomBackground.save(context, uri); null }
                catch (e: CustomBackground.TooLarge) { R.string.bg_too_large }
                catch (e: Exception) { R.string.bg_unsupported }
            }
            saving = false
            if (error != null) Toast.makeText(context, error, Toast.LENGTH_LONG).show()
            else { stamp = CustomBackground.stamp(context); onCustomSaved() }
        }
    }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Box(Modifier.fillMaxSize().clip(RoundedCornerShape(0.dp))) {
            AuroraBackground(animated = false)
            Column(Modifier.fillMaxSize().padding(if (tv) 48.dp else 24.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(stringResource(R.string.background), color = Color.White, fontSize = 26.sp)
                    Spacer(Modifier.weight(1f))
                    if (saving) CircularProgressIndicator(Modifier.size(24.dp), color = Color.White, strokeWidth = 2.dp)
                    if (!tv) {
                        TextButton(enabled = !saving, onClick = {
                            pick.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                        }) { Text(stringResource(R.string.bg_choose_photo)) }
                    }
                    TextButton(onClick = { uploading = !uploading }) {
                        Text(stringResource(if (uploading) R.string.bg_back_to_list else R.string.bg_scan_upload))
                    }
                    TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) }
                }
                val custom = remember(stamp) { CustomBackground.current(context) }
                if (uploading) {
                    UploadPanel(Modifier.weight(1f), onSaved = { stamp = CustomBackground.stamp(context); onCustomSaved() })
                } else LazyVerticalGrid(
                    columns = GridCells.Adaptive(if (tv) 260.dp else 170.dp),
                    modifier = Modifier.weight(1f),
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    if (custom != null) {
                        item(key = "custom-$stamp") {
                            Tile(HomeBackgrounds.CUSTOM, stringResource(R.string.bg_mine), current, onPick) {
                                withContext(Dispatchers.IO) { CustomBackground.thumb(custom.first, custom.second)?.asImageBitmap() }
                            }
                        }
                    }
                    item { Tile(HomeBackgrounds.AURORA, stringResource(R.string.bg_aurora), current, onPick, null) }
                    items(HomeBackgrounds.builtIn) { (id, name) ->
                        Tile(id, stringResource(name), current, onPick) {
                            withContext(Dispatchers.IO) { HomeBackgrounds.decodeAsset(context, "bg-$id-thumb.jpg", 512)?.asImageBitmap() }
                        }
                    }
                }
                Text(stringResource(R.string.bg_credit), color = Color.White.copy(alpha = 0.55f), fontSize = 12.sp, lineHeight = 16.sp)
            }
        }
    }
}

@Composable
private fun Tile(id: String, name: String, current: String, onPick: (String) -> Unit, loadThumb: (suspend () -> ImageBitmap?)?) {
    val selected = id == current
    val interaction = remember { MutableInteractionSource() }
    val focused by interaction.collectIsFocusedAsState()
    val thumb by produceState<ImageBitmap?>(null, id) { if (loadThumb != null) value = loadThumb() }
    val shape = RoundedCornerShape(12.dp)
    Column(
        Modifier.clickable(interactionSource = interaction, indication = null) { onPick(id) },
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(
            Modifier
                .fillMaxWidth()
                .aspectRatio(16f / 9f)
                .clip(shape)
                .background(Color.White.copy(alpha = 0.05f))
                .border(
                    width = if (selected || focused) 3.dp else 1.dp,
                    color = when { focused -> Color.White; selected -> AcColors.accent; else -> Color.White.copy(alpha = 0.15f) },
                    shape = shape,
                ),
        ) {
            val bitmap = thumb
            if (id == HomeBackgrounds.AURORA) AuroraBackground(animated = false)
            else if (bitmap != null) Image(bitmap, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            if (selected) {
                Icon(Icons.Filled.CheckCircle, contentDescription = null, tint = AcColors.accent,
                    modifier = Modifier.align(Alignment.TopEnd).padding(8.dp).size(28.dp).background(Color.White, RoundedCornerShape(50)))
            }
        }
        Text(name, color = if (selected) Color.White else Color.White.copy(alpha = 0.65f), fontSize = 14.sp)
        Spacer(Modifier.height(2.dp))
    }
}

/** 扫码上传：二维码 + 地址 + 进度。出现时开上传服务，离开就关（BackgroundUploadServer） */
@Composable
private fun UploadPanel(modifier: Modifier, onSaved: () -> Unit) {
    val context = LocalContext.current
    val tv = isTv()
    var state by remember { mutableStateOf<BackgroundUploadServer.State>(BackgroundUploadServer.State.Starting) }
    // "再传一张"：换一个新服务（新端口、新口令）
    var generation by remember { mutableStateOf(0) }
    val server = remember(generation) {
        BackgroundUploadServer(context.applicationContext) { new ->
            state = new
            if (new is BackgroundUploadServer.State.Done) onSaved()
        }
    }
    DisposableEffect(server) {
        server.start()
        onDispose { server.stop() }
    }
    val url = if (state is BackgroundUploadServer.State.Done || state is BackgroundUploadServer.State.Failed) null else server.url
    val qr = remember(url) {
        url?.let { com.journeyapps.barcodescanner.BarcodeEncoder().encodeBitmap(it, com.google.zxing.BarcodeFormat.QR_CODE, 640, 640).asImageBitmap() }
    }
    Row(modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(32.dp)) {
        Box(Modifier.size(if (tv) 320.dp else 280.dp).background(Color.White, RoundedCornerShape(16.dp)).padding(12.dp), contentAlignment = Alignment.Center) {
            if (qr != null) Image(qr, contentDescription = null, modifier = Modifier.fillMaxSize())
            else if (state == BackgroundUploadServer.State.Starting) CircularProgressIndicator(color = AcColors.accent)
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(stringResource(R.string.bg_upload_title), color = Color.White, fontSize = 22.sp)
            Text(stringResource(R.string.bg_upload_hint), color = Color.White.copy(alpha = 0.7f), fontSize = 15.sp, lineHeight = 21.sp)
            Text(stringResource(R.string.bg_upload_browser_hint), color = Color.White.copy(alpha = 0.55f), fontSize = 13.sp, lineHeight = 18.sp)
            if (url != null) Text(url, color = Color.White.copy(alpha = 0.55f), fontSize = 13.sp)
            when (val s = state) {
                is BackgroundUploadServer.State.Receiving -> {
                    androidx.compose.material3.LinearProgressIndicator(progress = { s.progress }, modifier = Modifier.fillMaxWidth(), color = AcColors.accent)
                    Text(stringResource(R.string.bg_upload_receiving, (s.progress * 100).toInt()), color = Color.White)
                }
                BackgroundUploadServer.State.Done -> Text(stringResource(R.string.bg_upload_done), color = Color(0xFF7DFFA8))
                is BackgroundUploadServer.State.Failed -> Text(stringResource(s.message), color = Color(0xFFFF8A8A))
                else -> {}
            }
            // 服务关了（传完、超时、出错）就收起二维码，要再传点这里生成新的
            if (state is BackgroundUploadServer.State.Done || state is BackgroundUploadServer.State.Failed) {
                TextButton(onClick = { state = BackgroundUploadServer.State.Starting; generation++ }) { Text(stringResource(R.string.bg_upload_again)) }
            }
        }
    }
}
