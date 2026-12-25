package dev.cmux.android

import android.icu.lang.UCharacter
import android.icu.lang.UProperty
import android.icu.text.BreakIterator
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp

// The Mac stores the palette names. The Android renderer uses these RGB swatches.
internal val wsSwatches = linkedMapOf(
    "grey" to "#8E8E93", "blue" to "#007AFF", "red" to "#FF3B30",
    "yellow" to "#FFCC00", "green" to "#34C759", "pink" to "#FF2D85",
    "purple" to "#AF52DE", "cyan" to "#32ADE6", "orange" to "#FF9500",
)

// Keep the Mac's symbol identifiers on the wire, even for Android glyphs.
private val symbols by lazy {
    with(Icons.Outlined) {
        linkedMapOf(
            "terminal" to Terminal, "globe" to Language, "iphone" to PhoneIphone,
            "server.rack" to Dns, "laptopcomputer" to LaptopMac, "desktopcomputer" to DesktopMac,
            "folder" to Folder, "folder.badge.plus" to CreateNewFolder, "doc" to Description,
            "doc.text" to Article, "doc.on.doc" to ContentCopy, "text.book.closed" to MenuBook,
            "book" to Book, "bookmark" to BookmarkBorder, "calendar" to CalendarToday,
            "clock" to Schedule, "hourglass" to HourglassEmpty, "list.bullet" to FormatListBulleted,
            "checklist" to Checklist, "checkmark.circle" to CheckCircle, "checkmark.square" to CheckBox,
            "pencil" to Edit, "paintbrush" to Brush, "paintpalette" to Palette, "camera" to CameraAlt,
            "photo" to Image, "video" to Videocam, "mic" to Mic, "headphones" to Headphones,
            "music.note" to MusicNote, "cloud" to Cloud, "cloud.sun" to WbCloudy, "sun.max" to WbSunny,
            "moon" to DarkMode, "snowflake" to AcUnit, "flame" to LocalFireDepartment, "bolt" to Bolt,
            "drop" to WaterDrop, "leaf" to Eco, "tree" to Park, "map" to Map, "location" to LocationOn,
            "airplane" to Flight, "car" to DirectionsCar, "bicycle" to PedalBike, "tram" to Tram,
            "house" to Home, "building" to Business, "briefcase" to WorkOutline, "shippingbox" to Inventory2,
            "cart" to ShoppingCart, "creditcard" to CreditCard, "dollarsign.circle" to MonetizationOn,
            "gift" to CardGiftcard, "star" to StarBorder, "heart" to FavoriteBorder, "flag" to Flag,
            "bell" to Notifications, "pin" to PushPin, "tag" to LocalOffer, "paperclip" to AttachFile,
            "envelope" to MailOutline, "paperplane" to Send, "bubble.left" to ChatBubbleOutline,
            "person" to Person, "person.2" to People, "person.3" to Groups, "hand.thumbsup" to ThumbUp,
            "eyes" to Visibility, "face.smiling" to SentimentSatisfiedAlt, "gamecontroller" to SportsEsports,
            "graduationcap" to School, "lightbulb" to Lightbulb, "lock" to Lock, "key" to Key,
            "shield" to Shield, "wifi" to Wifi, "network" to Hub, "link" to Link, "hammer" to Gavel,
            "wrench" to Build, "gear" to Settings, "cpu" to Memory, "ant" to BugReport,
            "chevron.left.forwardslash.chevron.right" to Code, "number" to Tag,
            "chart.bar" to BarChart, "chart.pie" to PieChart, "waveform" to GraphicEq,
            "square.stack" to Layers, "square.grid.2x2" to GridView, "circle" to RadioButtonUnchecked,
            "hexagon" to Hexagon, "magnifyingglass" to Search, "plus" to Add, "ellipsis" to MoreHoriz,
        )
    }
}

internal fun wsIcon(name: String): ImageVector? {
    if (name.isEmpty()) return null
    return symbols[when (name) {
        "phone" -> "iphone"
        "server" -> "server.rack"
        "apple.terminal" -> "terminal"
        else -> name.removeSuffix(".fill")
    }]
}

private fun singleEmoji(value: String): Boolean {
    if (value.isBlank() || value.length > 64) return false
    val graphemes = BreakIterator.getCharacterInstance()
    graphemes.setText(value)
    if (graphemes.next() != value.length) return false
    val code = value.codePointAt(0)
    return UCharacter.hasBinaryProperty(code, UProperty.EMOJI) &&
        (code > 0x7f || value.endsWith('\u20e3'))
}

@Composable
internal fun WorkspaceIconChoices(current: String, choose: (String) -> Unit) {
    var query by rememberSaveable { mutableStateOf("") }
    var emoji by rememberSaveable { mutableStateOf("") }
    val names = remember(query) { symbols.keys.filter { it.contains(query.trim(), ignoreCase = true) } }
    val colors = MaterialTheme.colorScheme
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(), singleLine = true,
            placeholder = { Text("Search symbols") }, leadingIcon = { Icon(Icons.Outlined.Search, null) })
        if (query.isEmpty()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(emoji, { emoji = it.take(64) }, Modifier.weight(1f), singleLine = true,
                    placeholder = { Text("One emoji") })
                TextButton({ choose(emoji) }, enabled = singleEmoji(emoji)) { Text("Use Emoji") }
            }
        }
        Text(when (names.size) {
            0 -> "No matching symbols"
            1 -> "1 symbol"
            else -> "${names.size} symbols"
        }, color = colors.onSurfaceVariant)
        LazyVerticalGrid(
            columns = GridCells.Adaptive(52.dp), modifier = Modifier.heightIn(max = 300.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            items(names, key = { it }) { name ->
                val chosen = current == name
                Box(
                    Modifier.height(52.dp).clip(RoundedCornerShape(10.dp))
                        .background(colors.onSurface.copy(alpha = if (chosen) .18f else .06f))
                        .semantics { selected = chosen }.clickable { choose(name) },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(symbols.getValue(name), name, tint = if (chosen) colors.primary else colors.onSurface)
                }
            }
        }
    }
}
