package dev.cmux.android

import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.material3.LocalContentColor
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Agent-chat backdrop from the focused Mac's resolved `chat` look. */
@Composable
internal fun MacAppearanceChatBackground(
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val state by LocalMacAppearance.current.state.collectAsState()
    val look = state.chatLook
    val background = look?.background?.let(::macAppearanceColor) ?: Color.Transparent
    val picture = state.wallpaper
    val bitmap by produceState<android.graphics.Bitmap?>(null, picture, look?.wallpaper) {
        value = if (picture == null || look?.wallpaper == null) null else {
            withContext(Dispatchers.Default) {
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeByteArray(picture, 0, picture.size, bounds)
                if (bounds.outWidth <= 0 || bounds.outHeight <= 0 ||
                    bounds.outWidth.toLong() * bounds.outHeight > 16_000_000L
                ) null else BitmapFactory.decodeByteArray(picture, 0, picture.size)
            }
        }
    }
    Box(modifier.background(if (look == null) Color.Transparent else background)) {
        if (bitmap != null && look != null) {
            Image(
                bitmap!!.asImageBitmap(), null, Modifier.fillMaxSize(),
                contentScale = ContentScale.Crop,
                alpha = (1.0 - look.backgroundOpacity).toFloat().coerceIn(0f, 1f),
            )
        }
        if (look != null && look.backgroundOpacity > 0) {
            Box(Modifier.fillMaxSize().background(background.copy(alpha = look.backgroundOpacity.toFloat())))
        }
        val ink = look?.foreground?.let(::macAppearanceColor)
        CompositionLocalProvider(LocalContentColor provides (ink ?: LocalContentColor.current)) {
            content()
        }
    }
}

internal fun macAppearanceColor(raw: String): Color = runCatching {
    Color(android.graphics.Color.parseColor(raw))
}.getOrElse { Color.Transparent }

@Composable
internal fun macChatBubbleColor(mine: Boolean, fallback: Color): Color {
    val state by LocalMacAppearance.current.state.collectAsState()
    val raw = if (mine) state.chatLook?.bubbles?.sent else state.chatLook?.bubbles?.received
    return raw?.let(::macAppearanceColor) ?: fallback
}
