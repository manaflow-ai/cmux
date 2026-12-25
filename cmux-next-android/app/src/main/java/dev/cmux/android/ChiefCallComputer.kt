package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.DarkMode
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

// The iOS CloudGate disables Chief info's Computer card in every build.
// Only the debug gallery can render these cases. Never ask a Mac for a desktop.
internal enum class ChiefComputerPreview(val title: String) {
    AWAKE("Awake"), ASLEEP("Asleep"), WAKING("Waking up"), UNAVAILABLE("Unavailable")
}

internal fun computerPreview(debug: Boolean, demo: Boolean, start: String): ChiefComputerPreview? {
    if (!debug || !demo) return null
    return when (start) {
        "chief-computer", "chief-computer-live" -> ChiefComputerPreview.AWAKE
        "chief-computer-asleep" -> ChiefComputerPreview.ASLEEP
        "chief-computer-waking" -> ChiefComputerPreview.WAKING
        "chief-computer-unavailable" -> ChiefComputerPreview.UNAVAILABLE
        else -> null
    }
}

@Composable
internal fun ChiefCallComputer(start: String, onBack: () -> Unit, open: (String) -> Unit) {
    val preview = computerPreview(BuildConfig.DEBUG, LocalDemo.current, start) ?: return
    val palette = MaterialTheme.colorScheme
    val machine = galleryMachines.first { machine ->
        when (preview) {
            ChiefComputerPreview.ASLEEP -> machine.status == GalleryMachineStatus.PAUSED
            ChiefComputerPreview.WAKING -> machine.status == GalleryMachineStatus.STARTING
            else -> machine.status == GalleryMachineStatus.RUNNING
        }
    }
    Column(Modifier.fillMaxSize().statusBarsPadding().verticalScroll(rememberScrollState())) {
        Box(Modifier.fillMaxWidth().padding(horizontal = 8.dp)) {
            IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
            Text("Chief", Modifier.align(Alignment.Center), style = MaterialTheme.typography.titleMedium)
        }
        Column(Modifier.widthIn(max = 600.dp).fillMaxWidth().align(Alignment.CenterHorizontally)
            .padding(horizontal = 16.dp, vertical = 20.dp)) {
            Text("Computer", Modifier.padding(start = 16.dp, bottom = 8.dp)
                .testTag("chief.settings.computer").semantics { heading() },
                color = palette.onSurfaceVariant, style = MaterialTheme.typography.titleSmall)
            Column(Modifier.clip(RoundedCornerShape(26.dp)).background(palette.surface)) {
                Box(Modifier.fillMaxWidth().aspectRatio(1.6f).clip(RectangleShape).background(Color.Black),
                    contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        val white = Color.White.copy(alpha = .8f)
                        when (preview) {
                            ChiefComputerPreview.AWAKE -> Box(Modifier.fillMaxSize().testTag("chief.settings.computer.screen")) {
                                StreamCloudDesktopPreview(machine.name)
                            }
                            ChiefComputerPreview.ASLEEP -> {
                                Icon(Icons.Default.DarkMode, null, Modifier.size(32.dp), tint = white)
                                Text("Computer is asleep", Modifier.testTag("chief.settings.computer.asleep"), color = white)
                            }
                            ChiefComputerPreview.WAKING -> {
                                CircularProgressIndicator(Modifier.size(22.dp), color = Color.White, strokeWidth = 2.dp)
                                Text("Waking up…", color = white)
                            }
                            ChiefComputerPreview.UNAVAILABLE -> Text("Computer isn't available", color = white)
                        }
                    }
                }
                Row(Modifier.fillMaxWidth().padding(16.dp).testTag("chief.settings.computer.state")
                    .semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically) {
                    Text(machine.name, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Spacer(Modifier.width(8.dp))
                    Text(preview.title, color = palette.onSurfaceVariant)
                }
            }
            if (preview == ChiefComputerPreview.AWAKE) {
                TextButton(onClick = { open("screen-sharing") }, modifier = Modifier.align(Alignment.CenterHorizontally)) {
                    Text("Open Screen Sharing")
                }
            }
        }
    }
}
