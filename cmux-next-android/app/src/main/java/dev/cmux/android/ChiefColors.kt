package dev.cmux.android

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import org.json.JSONObject

internal val LocalChiefColors = compositionLocalOf { ChiefColors() }
private val sentSwatches = listOf("0A84FF", "34C759", "AF52DE", "FF2D55", "FF9500", "FFD60A", "30B0C7", "8E8E93")
private val receivedSwatches = listOf("E9E9EB", "3B3B3D", "D6EAFF", "D9F7E0", "EADCF8", "FFE5CC", "1C2A4A")

private fun String.chiefColor() = Color(0xff000000.toInt() or toInt(16))
private fun Color.readableText(): Color {
    val blackContrast = (luminance() + .05f) / .05f
    val whiteContrast = 1.05f / (luminance() + .05f)
    return if (blackContrast > whiteContrast) Color.Black else Color.White
}

internal data class ChiefColors(
    val sent: String? = null, val sentText: String? = null,
    val received: String? = null, val receivedText: String? = null,
) {
    fun bubble(mine: Boolean, fallback: Color) = (if (mine) sent else received)?.chiefColor() ?: fallback
    fun text(mine: Boolean, bubble: Color, fallback: Color): Color =
        (if (mine) sentText else receivedText)?.chiefColor()
            ?: (if (mine) sent else received)?.let { bubble.readableText() } ?: fallback

    fun encode() = JSONObject().put("sent", sent).put("sentText", sentText)
        .put("received", received).put("receivedText", receivedText).toString()

    companion object {
        fun read(value: String?): ChiefColors {
            val fields = runCatching { JSONObject(value ?: return ChiefColors()) }.getOrNull() ?: return ChiefColors()
            fun hex(key: String) = fields.text(key)?.trim()?.removePrefix("#")
                ?.takeIf { Regex("[0-9a-fA-F]{6}").matches(it) }?.uppercase()
            return ChiefColors(hex("sent"), hex("sentText"), hex("received"), hex("receivedText"))
        }
    }
}

/** Independently editable fills and text, scoped to this phone's Mac and conversation. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun ChiefColorSheet(
    colors: ChiefColors, change: (ChiefColors) -> Unit, close: () -> Unit,
) {
    ModalBottomSheet(onDismissRequest = close) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween) {
                TextButton(onClick = { change(ChiefColors()) }, enabled = colors != ChiefColors()) { Text(stringResource(R.string.ios_chief_mobile_chief_colors_reset)) }
                Text(stringResource(R.string.ios_chief_mobile_chief_colors_title), style = MaterialTheme.typography.titleMedium)
                TextButton(onClick = close) { Text("Done") }
            }
            for (mine in listOf(true, false)) {
                val fill = if (mine) colors.sent else colors.received
                val text = if (mine) colors.sentText else colors.receivedText
                val swatches = if (mine) sentSwatches else receivedSwatches
                val owner = if (mine) "My Messages" else "Their Messages"
                Text(owner, Modifier.padding(top = 18.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(stringResource(R.string.ios_chief_mobile_chief_colors_bubble), Modifier.padding(vertical = 8.dp))
                FlowRow(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    for (entry in listOf(null) + swatches) {
                        val color = entry?.chiefColor() ?: MaterialTheme.colorScheme.surface
                        Box(Modifier.size(40.dp).clip(CircleShape)
                            .semantics { contentDescription = owner + " " + (entry ?: "Default") }
                            .clickable { change(if (mine) colors.copy(sent = entry) else colors.copy(received = entry)) }
                            .padding(4.dp).background(color, CircleShape)
                            .border(.5.dp, MaterialTheme.colorScheme.outlineVariant, CircleShape),
                            contentAlignment = Alignment.Center) {
                            if (entry == fill) Icon(Icons.Default.Check, "Selected", tint = color.readableText())
                            else if (entry == null) Icon(Icons.Default.Block, "Default", tint = MaterialTheme.colorScheme.outline)
                        }
                    }
                }
                var input by remember(text) { mutableStateOf(text.orEmpty()) }
                fun setText(value: String?) {
                    change(if (mine) colors.copy(sentText = value) else colors.copy(receivedText = value))
                }
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 8.dp)) {
                    OutlinedTextField(value = input, onValueChange = {
                        val clean = it.trim().removePrefix("#").uppercase()
                        if (clean.length <= 6 && clean.all { digit -> digit in "0123456789ABCDEF" }) {
                            input = clean
                            if (clean.length == 6 || clean.isEmpty()) setText(clean.ifEmpty { null })
                        }
                    }, singleLine = true, label = { Text("Text color") }, prefix = { Text("#") },
                        isError = input.length in 1..5, modifier = Modifier.weight(1f))
                    TextButton(onClick = { input = ""; setText(null) }, enabled = input.isNotEmpty()) { Text(stringResource(R.string.ios_chief_mobile_chief_colors_automatic)) }
                }
            }
            Text("Only this chat changes on this device.", Modifier.padding(vertical = 20.dp),
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}
