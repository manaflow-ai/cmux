package dev.cmux.android

import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaFormat
import android.media.MediaCodecList
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.view.Surface
import android.view.TextureView
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.android.asCoroutineDispatcher
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import java.nio.ByteBuffer
import java.util.ArrayDeque
import kotlin.math.min

/** The Rust BrowserStream delivers complete Annex-B access units from the Mac. */
@Composable
fun StreamVideo(
    frames: Flow<ByteArray>,
    modifier: Modifier = Modifier,
    onFrame: (width: Int, height: Int) -> Unit,
    onError: () -> Unit,
    onDrop: () -> Unit = onError,
    onDecode: (Int) -> Unit = {},
) = key(frames) {
    val frame by rememberUpdatedState(onFrame)
    val drop by rememberUpdatedState(onDrop)
    val error by rememberUpdatedState(onError)
    val decode by rememberUpdatedState(onDecode)
    val player = remember {
        StreamVideoPlayer({ w, h -> frame(w, h) }, { drop() }, { error() }, { decode(it) })
    }
    AndroidView(
        factory = { context ->
            TextureView(context).apply {
                isOpaque = false
                player.attach(this)
            }
        },
        modifier = modifier,
    )
    LaunchedEffect(player) { player.collect(frames) }
    DisposableEffect(player) { onDispose { player.close() } }
}

private class StreamVideoPlayer(
    private val frame: (Int, Int) -> Unit,
    private val drop: () -> Unit,
    private val error: () -> Unit,
    private val decode: (Int) -> Unit,
) : TextureView.SurfaceTextureListener {
    private val thread = HandlerThread("cmux-video").apply { start() }
    private val worker = Handler(thread.looper)
    private val ui = Handler(Looper.getMainLooper())
    private val decoder = StreamVideoCodec(worker, { ui.post { if (view != null) drop() } },
        { ui.post { if (view != null) error() } }) { surface, w, h, elapsed ->
        ui.post {
            val target = view ?: return@post
            if (target.surfaceTexture !== surface) return@post
            if (width != w || height != h) {
                width = w
                height = h
                fit(target)
            }
            frame(w, h)
            decode(elapsed)
        }
    }
    private var view: TextureView? = null
    private var width = 0
    private var height = 0

    fun attach(texture: TextureView) {
        view = texture
        texture.surfaceTextureListener = this
    }

    // Collect on the codec queue itself. The bounded Rust observer channel remains the
    // backpressure point, with no unbounded queue of posted byte arrays on either thread.
    suspend fun collect(frames: Flow<ByteArray>) = withContext(worker.asCoroutineDispatcher()) {
        frames.collect {
            decoder.submit(it)
            // A continuously full channel must still let output and surface callbacks run.
            yield()
        }
        // Finite playback can end with a picture still buffered in the decoder.
        decoder.finish()
    }

    private fun fit(target: TextureView) {
        val w = target.width.toFloat()
        val h = target.height.toFloat()
        val (scaleX, scaleY) = streamVideoFit(target.width, target.height, width, height) ?: return
        target.setTransform(Matrix().apply {
            setScale(scaleX, scaleY, w / 2f, h / 2f)
        })
    }

    override fun onSurfaceTextureAvailable(texture: SurfaceTexture, w: Int, h: Int) {
        worker.post { decoder.attach(texture) }
    }

    override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, w: Int, h: Int) {
        view?.let(::fit)
    }

    override fun onSurfaceTextureUpdated(texture: SurfaceTexture) = Unit

    override fun onSurfaceTextureDestroyed(texture: SurfaceTexture): Boolean {
        // Retain ownership until the codec has stopped writing, even during rotation.
        worker.post {
            decoder.detach()
            texture.release()
        }
        return false
    }

    fun close() {
        view?.surfaceTextureListener = null
        view = null
        worker.post {
            decoder.detach()
            thread.quitSafely()
        }
    }
}

/** All mutable codec state, including MediaCodec callbacks, lives on the same HandlerThread. */
private class StreamVideoCodec(
    private val worker: Handler,
    private val onDrop: () -> Unit,
    private val onError: () -> Unit,
    private val rendered: (SurfaceTexture, Int, Int, Int) -> Unit,
) : MediaCodec.Callback() {
    private var texture: SurfaceTexture? = null
    private var target: Surface? = null
    private var codec: MediaCodec? = null
    private var sps: ByteArray? = null
    private var pps: ByteArray? = null
    private val inputs = ArrayDeque<Int>()
    private val pending = ArrayDeque<ByteArray>()
    private var needsIdr = true
    private var ended = false
    private var eosSent = false
    private var drainingIdleFrame = false
    private var hasRendered = false
    private val drainFirstFrame = Runnable {
        // Some decoders reorder even low-latency AVC. If the host draws one
        // picture and then goes idle, no later packet will wake the decoder.
        if (!ended && !hasRendered && !eosSent && pending.isEmpty()) {
            drainingIdleFrame = true
            codec?.let { feed(it) }
        }
    }
    private var lastRequest = -1000L
    private var lastTimestamp = 0L

    fun attach(texture: SurfaceTexture) {
        this.texture = texture
        target = Surface(texture)
        if (pending.isNotEmpty()) configure()
        else if (sps != null) requestFrame() // A recreated surface needs fresh reference pictures.
    }

    fun detach() {
        reset()
        texture = null
        target?.release()
        target = null
    }

    private fun reset() {
        worker.removeCallbacks(drainFirstFrame)
        drainingIdleFrame = false
        hasRendered = false
        eosSent = false
        val previous = codec
        codec = null
        runCatching { previous?.release() }
        inputs.clear()
        pending.clear()
        needsIdr = true
    }

    private fun requestFrame() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastRequest >= 250) {
            lastRequest = now
            onDrop()
        }
    }

    private fun lostFrame() {
        reset()
        requestFrame()
    }

    fun submit(bytes: ByteArray) {
        if (bytes.size > MAX_FRAME_BYTES) return lostFrame()
        val unit = StreamVideoConfig.parse(bytes) ?: return lostFrame()
        if ((unit.sps != null && !unit.sps.contentEquals(sps)) ||
            (unit.pps != null && !unit.pps.contentEquals(pps))) {
            reset()
            sps = unit.sps ?: sps
            pps = unit.pps ?: pps
        }
        if (!unit.picture) return
        // EOS ends this codec instance, never the live Rust stream. An IDR
        // restarts it directly. Otherwise ask the host for a fresh keyframe.
        if (drainingIdleFrame && eosSent) reset()
        else drainingIdleFrame = false
        if (pending.size >= 4) lostFrame()
        if ((needsIdr && !unit.idr) || sps == null || pps == null) return requestFrame()
        needsIdr = false
        pending.addLast(bytes)
        if (codec == null && target != null) configure()
        codec?.let { feed(it) }
    }

    private fun createAvcDecoder(): MediaCodec {
        // The emulator's Goldfish bridge can hold an IDR indefinitely when the
        // browser stops drawing. Keep the platform default on physical devices.
        val mime = MediaFormat.MIMETYPE_VIDEO_AVC
        val decoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
            !it.isEncoder && it.supportedTypes.any { type -> type.equals(mime, ignoreCase = true) }
        }
        if (decoders.firstOrNull()?.name?.contains(".goldfish.") == true) {
            val software = decoders.firstOrNull {
                it.name == "c2.android.avc.decoder" || it.name == "OMX.google.h264.decoder"
            }
            if (software != null) {
                runCatching { MediaCodec.createByCodecName(software.name) }.getOrNull()?.let { return it }
            }
        }
        return MediaCodec.createDecoderByType(mime)
    }

    private fun configure() {
        val surface = target ?: return
        val sequence = sps ?: return
        val picture = pps ?: return
        try {
            // The codec reports the final crop when it produces output. Unsupported SPS
            // extensions get a conservative initial size while it reads the full header.
            val (width, height) = StreamVideoConfig.dimensions(sequence) ?: (1280 to 720)
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
                setByteBuffer("csd-0", ByteBuffer.wrap(sequence))
                setByteBuffer("csd-1", ByteBuffer.wrap(picture))
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, MAX_FRAME_BYTES)
                if (Build.VERSION.SDK_INT >= 30) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            val next = createAvcDecoder()
            codec = next
            next.setCallback(this, worker)
            next.configure(format, surface, null, 0)
            next.start()
        } catch (_: Exception) {
            reset()
            onError()
        }
    }

    fun finish() {
        ended = true
        codec?.let { feed(it) }
    }

    private fun feed(active: MediaCodec) {
        try {
            while (pending.isNotEmpty() && inputs.isNotEmpty()) {
                val index = inputs.removeFirst()
                val bytes = pending.removeFirst()
                val input = active.getInputBuffer(index) ?: return lostFrame()
                input.clear()
                if (input.remaining() < bytes.size) return lostFrame()
                input.put(bytes)
                lastTimestamp = maxOf(lastTimestamp + 1, SystemClock.elapsedRealtimeNanos() / 1000)
                active.queueInputBuffer(index, 0, bytes.size, lastTimestamp, 0)
                if (!hasRendered && !ended) {
                    worker.removeCallbacks(drainFirstFrame)
                    worker.postDelayed(drainFirstFrame, 500L)
                }
            }
            if ((ended || drainingIdleFrame) && !eosSent && pending.isEmpty() && inputs.isNotEmpty()) {
                eosSent = true
                active.queueInputBuffer(inputs.removeFirst(), 0, 0, lastTimestamp + 1, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            }
        } catch (_: Exception) {
            lostFrame()
        }
    }

    override fun onInputBufferAvailable(active: MediaCodec, index: Int) {
        if (codec !== active) return
        inputs.addLast(index)
        feed(active)
    }

    // The output callback fires independently of new frames. Even an idle page with a
    // single IDR renders after INFO_OUTPUT_FORMAT_CHANGED, with its actual crop size.
    override fun onOutputBufferAvailable(active: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
        if (codec !== active) return
        try {
            val source = texture ?: return
            val format = active.getOutputFormat(index)
            val w = format.extent(MediaFormat.KEY_WIDTH, "crop-left", "crop-right")
            val h = format.extent(MediaFormat.KEY_HEIGHT, "crop-top", "crop-bottom")
            // In surface mode BufferInfo.size may be zero because decoded pixels
            // are owned by the Surface. Dimensions and output flags identify the
            // picture independently of the byte-buffer payload.
            val config = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
            val eos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
            val show = !config && (!eos || info.size > 0) && w > 0 && h > 0
            active.releaseOutputBuffer(index, show)
            if (show) {
                hasRendered = true
                worker.removeCallbacks(drainFirstFrame)
                val elapsed = SystemClock.elapsedRealtimeNanos() / 1000 - info.presentationTimeUs
                rendered(source, w, h, elapsed.coerceIn(0, Int.MAX_VALUE.toLong()).toInt())
            }
        } catch (_: Exception) {
            lostFrame()
        }
    }

    private fun MediaFormat.extent(key: String, low: String, high: String): Int =
        if (containsKey(low) && containsKey(high)) getInteger(high) - getInteger(low) + 1 else getInteger(key)

    override fun onOutputFormatChanged(active: MediaCodec, format: MediaFormat) = Unit
    override fun onError(active: MediaCodec, error: MediaCodec.CodecException) {
        if (codec !== active) return
        reset()
        if (error.isRecoverable || error.isTransient) requestFrame() else onError()
    }

    companion object {
        const val MAX_FRAME_BYTES = 4 * 1024 * 1024
    }
}

/** TextureView scales its content to fill. Undo only the stretched axis, about its center. */
internal fun streamVideoFit(w: Int, h: Int, pictureWidth: Int, pictureHeight: Int): Pair<Float, Float>? {
    if (w <= 0 || h <= 0 || pictureWidth <= 0 || pictureHeight <= 0) return null
    val scale = min(w.toFloat() / pictureWidth, h.toFloat() / pictureHeight)
    return pictureWidth * scale / w to pictureHeight * scale / h
}
