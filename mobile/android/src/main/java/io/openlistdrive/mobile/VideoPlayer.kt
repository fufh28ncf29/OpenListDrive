package io.openlistdrive.mobile

import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.view.WindowManager
import androidx.activity.compose.LocalActivity
import androidx.compose.ui.platform.LocalConfiguration
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.*
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import java.util.Locale

internal fun videoTime(ms: Long): String {
    if (ms < 0) return "--:--"
    val seconds = ms / 1000
    return if (seconds >= 3600) String.format(Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    else String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60)
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
internal fun VideoPlayerStage(drive: Drive, entry: Entry, onClose: () -> Unit) = key(drive, entry.path) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val activity = LocalActivity.current
    val wide = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE
    DisposableEffect(activity) {
        val original = activity?.requestedOrientation
        onDispose {
            if (activity != null && original != null && activity.requestedOrientation != original) {
                activity.requestedOrientation = original
            }
        }
    }
    DisposableEffect(activity, wide) {
        val win = activity?.window
        val controls = win?.let { WindowCompat.getInsetsController(it, it.decorView) }
        val previous = controls?.systemBarsBehavior
        val cutout = win?.attributes?.layoutInDisplayCutoutMode
        val bars = WindowInsetsCompat.Type.systemBars()
        if (wide && win != null && controls != null) {
            win.attributes = win.attributes.apply {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            }
            controls.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controls.hide(bars)
        }
        onDispose {
            if (wide && win != null && controls != null) {
                controls.show(bars)
                if (previous != null) controls.systemBarsBehavior = previous
                if (cutout != null) win.attributes = win.attributes.apply { layoutInDisplayCutoutMode = cutout }
            }
        }
    }
    val engine = remember(owner) {
        ExoPlayer.Builder(context)
            .setSeekBackIncrementMs(10_000)
            .setSeekForwardIncrementMs(10_000)
            .setLoadControl(DefaultLoadControl.Builder()
                .setBufferDurationsMs(5000, 20000, 1000, 2000)
                .setTargetBufferBytes(24 * 1024 * 1024)
                .setPrioritizeTimeOverSizeThresholds(true).build())
            .build().apply {
                setAudioAttributes(AudioAttributes.DEFAULT, true)
                setHandleAudioBecomingNoisy(true)
                setMediaItem(MediaItem.fromUri(drive.link(entry).toString()))
            }
    }
    var visible by remember { mutableStateOf(true) }
    var zoom by remember { mutableStateOf(false) }
    var speed by remember { mutableFloatStateOf(1f) }
    var elapsed by remember { mutableLongStateOf(0L) }
    var length by remember { mutableLongStateOf(C.TIME_UNSET) }
    var scrub by remember { mutableStateOf<Float?>(null) }
    var seekable by remember { mutableStateOf(false) }
    var playing by remember { mutableStateOf(false) }
    var buffering by remember { mutableStateOf(true) }
    var failure by remember { mutableStateOf<String?>(null) }

    var interaction by remember { mutableIntStateOf(0) }
    LaunchedEffect(wide, playing, buffering, visible, scrub, interaction) {
        if (wide && playing && !buffering && visible && scrub == null) {
            delay(3500)
            visible = false
        }
    }

    DisposableEffect(engine) {
        val listener = object : Player.Listener {
            override fun onEvents(player: Player, events: Player.Events) {
                playing = player.playWhenReady && player.playbackState != Player.STATE_ENDED && player.playerError == null
                buffering = player.playbackState == Player.STATE_BUFFERING
                length = player.duration
                seekable = player.isCurrentMediaItemSeekable && length > 0
                failure = player.playerError?.errorCodeName
                if (!playing) visible = true
            }
        }
        val lifecycle = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) engine.pause()
        }
        owner.lifecycle.addObserver(lifecycle)
        engine.addListener(listener)
        engine.prepare()
        if (owner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) engine.play()
        onDispose {
            owner.lifecycle.removeObserver(lifecycle)
            engine.removeListener(listener)
            engine.release()
        }
    }
    LaunchedEffect(engine, visible) {
        while (visible) {
            elapsed = engine.currentPosition.coerceAtLeast(0)
            delay(250)
        }
    }
    fun toggle() {
        if (playing) engine.pause() else {
            if (engine.playbackState == Player.STATE_ENDED) engine.seekTo(0)
            if (engine.playerError != null) engine.prepare()
            engine.play()
        }
    }

    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        AndroidView(
            factory = { PlayerView(it).apply { useController = false } },
            update = {
                it.player = engine
                it.resizeMode = if (zoom) AspectRatioFrameLayout.RESIZE_MODE_ZOOM else AspectRatioFrameLayout.RESIZE_MODE_FIT
            },
            onRelease = { it.player = null },
            modifier = Modifier.fillMaxSize()
        )
        // The touch surface is a sibling of the video, behind the controls.
        Box(Modifier.matchParentSize().pointerInput(engine) {
            detectTapGestures(onTap = { visible = !visible }, onDoubleTap = { toggle() })
        })
        if (buffering) CircularProgressIndicator(color = Color.White)
        failure?.let { code ->
            Button(onClick = { engine.prepare(); engine.play() }) { Text("播放失败 · 点击重试\n$code") }
        }
        CompositionLocalProvider(LocalContentColor provides Color.White) {
            if (wide && visible) {
                Row(Modifier.align(Alignment.TopStart).fillMaxWidth()
                    .background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = .7f), Color.Transparent)))
                    .displayCutoutPadding(), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onClose) { Icon(Icons.Default.Close, "关闭") }
                    Text(entry.name, maxLines = 1, style = MaterialTheme.typography.titleSmall)
                }
            }
            if (!visible && !wide) {
                IconButton(onClick = { visible = true }, modifier = Modifier.align(Alignment.BottomEnd)) {
                    Icon(Icons.Default.Tune, "显示播放控制栏")
                }
            } else if (visible) {
                Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().displayCutoutPadding()
                    .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = .86f))))
                    .padding(horizontal = 12.dp, vertical = 4.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(videoTime(scrub?.let { (it * length).toLong() } ?: elapsed), style = MaterialTheme.typography.labelMedium)
                        Slider(
                            value = scrub ?: if (length > 0) (elapsed.toFloat() / length).coerceIn(0f, 1f) else 0f,
                            enabled = seekable,
                            onValueChange = { scrub = it },
                            onValueChangeFinished = {
                                val fraction = scrub
                                if (fraction != null && seekable) {
                                    elapsed = (fraction * length).toLong().coerceIn(0L, length)
                                    engine.seekTo(elapsed)
                                }
                                scrub = null
                            },
                            modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                            colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = Color(0xFF56CCF2))
                        )
                        Text(videoTime(length), style = MaterialTheme.typography.labelMedium)
                    }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceEvenly) {
                        IconButton(enabled = seekable, onClick = { interaction++; engine.seekBack() }) { Icon(Icons.Default.Replay10, "后退十秒") }
                        IconButton(onClick = { toggle() }) {
                            Icon(if (playing) Icons.Default.Pause else Icons.Default.PlayArrow, if (playing) "暂停" else "播放", Modifier.size(34.dp))
                        }
                        IconButton(enabled = seekable, onClick = { interaction++; engine.seekForward() }) { Icon(Icons.Default.Forward10, "前进十秒") }
                        TextButton(onClick = {
                            val speeds = listOf(1f, 1.25f, 1.5f, 2f, .75f)
                            speed = speeds[(speeds.indexOf(speed) + 1) % speeds.size]
                            interaction++
                            engine.setPlaybackSpeed(speed)
                        }) { Text("${speed}×", color = Color.White) }
                        IconButton(onClick = { interaction++; zoom = !zoom }) {
                            Icon(if (zoom) Icons.Default.FitScreen else Icons.Default.CropFree, "适应画面或填满")
                        }
                        IconButton(onClick = {
                            activity?.requestedOrientation = if (wide) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                        }) {
                            Icon(if (wide) Icons.Default.FullscreenExit else Icons.Default.Fullscreen, if (wide) "退出横屏" else "横屏全屏")
                        }
                    }
                }
            }
        }
    }
}
