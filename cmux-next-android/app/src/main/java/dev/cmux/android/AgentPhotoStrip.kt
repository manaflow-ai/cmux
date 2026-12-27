package dev.cmux.android

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Photo
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties

@Composable
internal fun RecordedPhotoStrip(row: AgentRow, loader: AgentPromptImages?) {
    val images = row.recordedImages
    if (images.isEmpty()) return
    // Include the source in the key so a previous session's pixels and any open preview
    // are discarded synchronously when the chat, team, connection or selected tab changes.
    key(loader, row.id, images) {
        var opened by remember { mutableIntStateOf(-1) }
        Row(
            Modifier.fillMaxWidth().padding(bottom = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End),
        ) {
            images.take(3).forEachIndexed { index, image ->
                val size = if (images.size == 1) Modifier.size(200.dp, 150.dp) else Modifier.size(96.dp)
                val extra = if (index == 2) images.size - 3 else 0
                val label = "Image, ${image.name}" + if (extra > 0) ", $extra more" else ""
                Box(
                    size.clip(RoundedCornerShape(16.dp)).background(MaterialTheme.colorScheme.onSurface.copy(.08f))
                        .semantics { contentDescription = label }
                        .clickable(enabled = loader != null, onClickLabel = "Open full screen") { opened = index },
                    contentAlignment = Alignment.Center,
                ) {
                    RecordedPhoto(loader, row, image, if (images.size == 1) 600 else 288, full = false)
                    if (extra > 0) Box(Modifier.matchParentSize().background(Color.Black.copy(.45f)),
                        contentAlignment = Alignment.Center) {
                        Text("+$extra", color = Color.White, style = MaterialTheme.typography.titleLarge)
                    }
                }
            }
        }
        if (opened in images.indices && loader != null) {
            Dialog(onDismissRequest = { opened = -1 }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
                val pager = rememberPagerState(initialPage = opened) { images.size }
                Box(Modifier.fillMaxSize().background(Color.Black).safeDrawingPadding()) {
                    HorizontalPager(pager, Modifier.fillMaxSize().testTag("agent.photo.pages")) { page ->
                        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                            RecordedPhoto(loader, row, images[page], 1536, full = true)
                        }
                    }
                    if (images.size > 1) Text("${pager.currentPage + 1} / ${images.size}",
                        Modifier.align(Alignment.TopCenter).padding(top = 12.dp), color = Color.White)
                    IconButton(onClick = { opened = -1 }, modifier = Modifier.align(Alignment.TopEnd)
                        .background(Color.Black.copy(.6f), CircleShape)) {
                        Icon(Icons.Outlined.Close, "Close image", tint = Color.White)
                    }
                }
            }
        }
    }
}

@Composable
private fun RecordedPhoto(
    loader: AgentPromptImages?, row: AgentRow, image: AgentRecordedImage, side: Int, full: Boolean,
) {
    key(loader, image, side) {
        var photo by remember { mutableStateOf<ImageBitmap?>(null) }
        var failed by remember { mutableStateOf(false) }
        var attempt by remember { mutableIntStateOf(0) }
        LaunchedEffect(attempt) {
            if (loader == null) return@LaunchedEffect
            failed = false
            photo = loader.read(row, image) { bytes, type ->
                decodeAgentBitmap(bytes, type, side)?.asImageBitmap()
            }
            failed = photo == null
        }
        val bitmap = photo
        when {
            bitmap != null -> Image(
                bitmap, if (full) image.name else null, Modifier.fillMaxSize().testTag("agent.photo.${image.index}.$side"),
                contentScale = if (full) ContentScale.Fit else ContentScale.Crop,
            )
            !full -> Icon(Icons.Outlined.Photo, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
            failed -> TextButton(onClick = { attempt++ }) {
                Icon(Icons.Outlined.Refresh, null, tint = Color.White)
                Text("Retry image", color = Color.White)
            }
            else -> CircularProgressIndicator(color = Color.White)
        }
    }
}
