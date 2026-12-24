package dev.cmux.android

import android.content.ContentResolver
import android.graphics.SurfaceTexture
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.net.Uri
import android.view.Surface
import android.view.TextureView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.*

/** TextureView stays in the same transformed layer as the bubble's poster during dismissal. */
@Composable
internal fun ChiefMediaVideo(
    uri: Uri,
    title: String,
    modifier: Modifier,
    controls: Boolean,
    onError: () -> Unit,
) = key(uri) {
    val resolver = LocalContext.current.contentResolver
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val reportError by rememberUpdatedState(onError)
    val video = remember { ChiefVideoPlayer { reportError() } }

    DisposableEffect(video) { onDispose { video.release() } }
    DisposableEffect(lifecycle, video) {
        val observer = LifecycleEventObserver { _, _ ->
            video.foreground(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    LaunchedEffect(video) { video.prepare(resolver, uri) }
    // Opening starts playback only when the transition settles. After that,
    // hiding controls (including on the return flight) doesn't interrupt it.
    LaunchedEffect(video, controls) { if (controls) video.present() }
    Box(modifier, contentAlignment = Alignment.Center) {
        AndroidView(
            factory = { context ->
                TextureView(context).apply {
                    isOpaque = false
                    surfaceTextureListener = video
                }
            },
            update = { it.contentDescription = title },
            modifier = Modifier.matchParentSize(),
        )
        if (controls) {
            if (!video.ready) CmuxSpinner(Modifier.size(28.dp), color = Color.White)
            else ChiefVideoControls(video, Modifier.align(Alignment.BottomCenter))
        }
    }
}

@Composable
private fun ChiefVideoControls(video: ChiefVideoPlayer, modifier: Modifier) {
    var seek by remember { mutableStateOf<Int?>(null) }
    LaunchedEffect(video.playing) {
        while (video.playing && isActive) {
            video.updatePosition()
            delay(250)
        }
    }
    val time = seek ?: video.position
    Row(
        modifier.fillMaxWidth().padding(8.dp)
            .background(Color.Black.copy(alpha = .66f), RoundedCornerShape(24.dp))
            .padding(end = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onClick = video::toggle) {
            Icon(
                if (video.playing) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                if (video.playing) "Pause" else "Play",
                tint = Color.White,
            )
        }
        Slider(
            value = time.toFloat(),
            onValueChange = { seek = it.toInt() },
            onValueChangeFinished = {
                seek?.let(video::seek)
                seek = null
            },
            enabled = video.duration > 0,
            valueRange = 0f..video.duration.coerceAtLeast(1).toFloat(),
            modifier = Modifier.weight(1f).semantics { contentDescription = "Seek video" },
            colors = SliderDefaults.colors(
                thumbColor = Color.White,
                activeTrackColor = Color.White,
                inactiveTrackColor = Color.White.copy(alpha = .4f),
            ),
        )
        val seconds = time / 1000
        Text(
            "${seconds / 60}:${(seconds % 60).toString().padStart(2, '0')}",
            Modifier.padding(start = 8.dp), color = Color.White, fontSize = 12.sp, maxLines = 1,
        )
    }
}

/** Platform player calls and callbacks stay on the main looper. Only opening
 * a picker or private FileProvider descriptor may block on a provider. */
private class ChiefVideoPlayer(private val onError: () -> Unit) : TextureView.SurfaceTextureListener {
    private var player: MediaPlayer? = null
    private var surface: Surface? = null
    private var released = false
    private var foreground = false
    private var presented = false
    private var wantsPlay = true
    var ready by mutableStateOf(false)
        private set
    var playing by mutableStateOf(false)
        private set
    var duration by mutableIntStateOf(0)
        private set
    var position by mutableIntStateOf(0)
        private set

    suspend fun prepare(resolver: ContentResolver, uri: Uri) {
        try {
            require(uri.scheme == ContentResolver.SCHEME_CONTENT && !uri.authority.isNullOrBlank())
            withContext(Dispatchers.IO) {
                checkNotNull(resolver.openAssetFileDescriptor(uri, "r")).use { file ->
                    withContext(Dispatchers.Main.immediate) {
                        if (!released) {
                            val instance = MediaPlayer()
                            player = instance
                            instance.setAudioAttributes(AudioAttributes.Builder()
                                .setUsage(AudioAttributes.USAGE_MEDIA)
                                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                            instance.setOnErrorListener { source, _, _ ->
                                if (source === player) fail()
                                true
                            }
                            instance.setOnCompletionListener { source ->
                                if (source === player) {
                                    playing = false
                                    wantsPlay = false
                                    position = duration
                                }
                            }
                            instance.setOnPreparedListener { source ->
                                if (source === player) {
                                    operate {
                                        duration = it.duration.coerceAtLeast(0)
                                        ready = true
                                    }
                                    syncPlayback()
                                }
                            }
                            instance.setSurface(surface)
                            // Pass only a local descriptor. A failed open must never
                            // fall back to MediaPlayer's URI/network resolution.
                            instance.setDataSource(file)
                            instance.prepareAsync()
                        }
                    }
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            fail()
        }
    }

    private fun operate(block: (MediaPlayer) -> Unit) {
        val current = player ?: return
        try {
            block(current)
        } catch (_: RuntimeException) {
            fail()
        }
    }

    fun foreground(active: Boolean) {
        foreground = active
        syncPlayback()
    }

    fun present() {
        presented = true
        syncPlayback()
    }

    fun toggle() {
        wantsPlay = !wantsPlay
        if (wantsPlay && duration > 0 && position >= duration) seek(0)
        syncPlayback()
    }

    private fun syncPlayback() {
        if (!ready) return
        val play = foreground && presented && surface != null && wantsPlay
        if (play == playing) return
        operate {
            if (play) it.start() else it.pause()
            playing = play
        }
    }

    fun seek(ms: Int) {
        if (!ready || duration <= 0) return
        operate {
            position = ms.coerceIn(0, duration)
            it.seekTo(position.toLong(), MediaPlayer.SEEK_CLOSEST)
        }
    }

    fun updatePosition() {
        if (playing) operate { position = it.currentPosition.coerceAtLeast(0) }
    }

    override fun onSurfaceTextureAvailable(texture: SurfaceTexture, width: Int, height: Int) {
        if (released) return
        surface = Surface(texture)
        operate { it.setSurface(surface) }
        syncPlayback()
    }

    override fun onSurfaceTextureDestroyed(texture: SurfaceTexture): Boolean {
        val old = surface
        surface = null
        syncPlayback()
        operate { it.setSurface(null) }
        old?.release()
        return true
    }

    override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, width: Int, height: Int) = Unit
    override fun onSurfaceTextureUpdated(texture: SurfaceTexture) = Unit

    private fun fail() {
        if (!released) {
            release()
            onError()
        }
    }

    fun release() {
        if (released) return
        released = true
        val instance = player
        player = null
        ready = false
        playing = false
        instance?.release()
        surface?.release()
        surface = null
    }
}
