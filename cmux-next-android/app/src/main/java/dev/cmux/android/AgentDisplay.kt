package dev.cmux.android

import android.content.SharedPreferences
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.roundToInt
import org.json.JSONArray
import org.json.JSONObject

/** ChatDisplaySettings uses 17 point body text at Actual Size. Android's font scale
 * remains in effect underneath each of these relative steps. */
internal object AgentDisplayZoom {
    val factors = listOf(14, 15, 16, 17, 19, 21, 23, 28, 33, 40).map { it / 17f }
    fun step(value: Float, delta: Int): Float {
        val nearest = factors.indices.minBy { abs(factors[it] - value) }
        return factors[(nearest + delta).coerceIn(factors.indices)]
    }
}

internal data class AgentDisplaySettings(val zoom: Float = 1f, val fullWidth: Boolean = true)

/** The owner is a team, Mac and session digest. Store only the newest 300 overrides. */
internal class AgentDisplayStore(private val prefs: SharedPreferences) {
    private val index = "agent.display.index.v1"
    private fun key(owner: String) = "agent.display.v1.$owner"

    fun read(owner: String?): AgentDisplaySettings {
        val raw = owner?.let { prefs.getString(key(it), null) } ?: return AgentDisplaySettings()
        return runCatching {
            val value = JSONObject(raw)
            val zoom = value.getDouble("zoom").toFloat()
            require(zoom in AgentDisplayZoom.factors.first()..AgentDisplayZoom.factors.last())
            AgentDisplaySettings(zoom, value.getBoolean("fullWidth"))
        }.getOrDefault(AgentDisplaySettings())
    }

    fun write(owner: String?, settings: AgentDisplaySettings) {
        if (owner == null) return
        val entries = runCatching { JSONArray(prefs.getString(index, "[]") ?: "[]") }.getOrDefault(JSONArray())
        val ordered = (0 until entries.length()).map { entries.optString(it) }
            .filter { it.isNotBlank() && it != owner }.distinct().toMutableList()
        val edit = prefs.edit()
        if (settings == AgentDisplaySettings()) {
            edit.remove(key(owner))
        } else {
            ordered += owner
            val encoded = JSONObject().put("zoom", settings.zoom).put("fullWidth", settings.fullWidth)
            edit.putString(key(owner), encoded.toString())
        }
        while (ordered.size > 300) edit.remove(key(ordered.removeAt(0)))
        edit.putString(index, JSONArray(ordered).toString()).apply()
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentDisplay(
    zoom: Float, fullWidth: Boolean, change: (Float, Boolean) -> Unit, dismiss: () -> Unit,
) {
    val percent = (zoom * 100f).roundToInt()
    ModalBottomSheet(onDismissRequest = dismiss) {
        Column(
            Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = { change(1f, true) }, enabled = zoom != 1f || !fullWidth) { Text("Reset") }
                Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
                    Text("Text and Width", style = MaterialTheme.typography.titleMedium)
                }
                TextButton(onClick = dismiss) { Text("Done") }
            }
            Text("Text Size", style = MaterialTheme.typography.titleMedium)
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                IconButton(onClick = { change(AgentDisplayZoom.step(zoom, -1), fullWidth) }, enabled = zoom > AgentDisplayZoom.factors.first()) {
                    Icon(Icons.Outlined.Remove, "Zoom Out")
                }
                Text("$percent%", Modifier.semantics { contentDescription = "Text size $percent percent" })
                IconButton(onClick = { change(AgentDisplayZoom.step(zoom, 1), fullWidth) }, enabled = zoom < AgentDisplayZoom.factors.last()) {
                    Icon(Icons.Outlined.Add, "Zoom In")
                }
            }
            TextButton(onClick = { change(1f, fullWidth) }, enabled = zoom != 1f) { Text("Actual Size") }
            Text("Only this chat changes. Other chats keep your text size.", color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text("Width", style = MaterialTheme.typography.titleMedium)
            listOf(true to "Full Width", false to "Standard").forEach { (full, label) ->
                Row(
                    Modifier.fillMaxWidth().heightIn(min = 48.dp)
                        .selectable(selected = fullWidth == full, role = Role.RadioButton, onClick = { change(zoom, full) }),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    RadioButton(selected = fullWidth == full, onClick = null)
                    Text(label, Modifier.padding(start = 12.dp))
                }
            }
            Text("Standard limits the chat to 720 dp on wide screens.", color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}
