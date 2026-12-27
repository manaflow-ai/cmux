package dev.cmux.android

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.platform.LocalContext
import androidx.core.app.ActivityOptionsCompat
import kotlinx.coroutines.launch

/**
 * Register before the first tap. On both first open and reopen, let the menu close for one frame
 * before launching the system picker. The system owns the library and may apply its own motion
 * preferences. No permission to enumerate the user's media is necessary.
 */
@Composable
internal fun rememberFeedMediaPicker(
    limit: Int,
    failure: () -> Unit,
    picked: (List<Uri>) -> Unit,
): () -> Unit {
    require(limit in 1..12)
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var opening by remember { mutableStateOf(false) }
    fun finish(uris: List<Uri>) {
        opening = false
        picked(uris.filter { it.scheme == "content" && !it.authority.isNullOrBlank() }.distinct().take(limit))
    }
    val openLibrary: (PickVisualMediaRequest, ActivityOptionsCompat) -> Unit
    if (limit == 1) {
        val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) {
            finish(listOfNotNull(it))
        }
        openLibrary = { request, transition -> picker.launch(request, transition) }
    } else {
        val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(limit)) {
            finish(it)
        }
        openLibrary = { request, transition -> picker.launch(request, transition) }
    }
    return {
        if (!opening) {
            opening = true
            scope.launch {
                withFrameNanos { }
                val transition = ActivityOptionsCompat.makeCustomAnimation(
                    context, R.anim.feed_photo_enter, R.anim.feed_photo_hold,
                )
                val request = PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)
                try {
                    openLibrary(request, transition)
                } catch (_: RuntimeException) {
                    opening = false
                    failure()
                }
            }
        }
    }
}
