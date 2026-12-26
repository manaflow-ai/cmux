package dev.cmux.android

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.Forward
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import org.json.JSONObject

/** A bounded, transcript-ordered selection. Attachments stay explicit metadata.
 * They are never flattened into text or silently copied across accounts/Macs. */
internal data class ChiefForwardDraft(val messages: List<ChiefBubble>) {
    val text: String = messages.map { it.body }.filter { it.isNotEmpty() }.joinToString("\n")
    val attachmentParts: List<JSONObject> = messages.flatMap { row ->
        row.files.filter { it.optString("type") == "attachment" }
    }
    val pickedLocalAttachments: Int = messages.sumOf {
        when {
            it.localAttachments.isNotEmpty() -> it.localAttachments.size
            it.attachment != null -> 1
            else -> 0
        }
    }
    val attachmentCount: Int = attachmentParts.size + pickedLocalAttachments
    /** Bytes belong to the source Mac/account. Until a same-owner download/re-upload
     * handshake exists, disabling Forward is safer than leaking or losing them. */
    val blockedReason: String? = attachmentCount.takeIf { it > 0 }?.let {
        "Forwarding attachments is unavailable until this Mac confirms the file owner."
    }
    val canForward: Boolean get() = messages.isNotEmpty() && blockedReason == null
    val isEmpty: Boolean get() = messages.isEmpty()
}

internal fun chiefForwardDraft(rows: List<ChiefBubble>, selectedIDs: Set<String>): ChiefForwardDraft =
    ChiefForwardDraft(rows.filter { it.id in selectedIDs && !it.retracted })

internal fun chiefSelectionToggle(selectedIDs: Set<String>, rowID: String): Set<String> =
    if (rowID in selectedIDs) selectedIDs - rowID else selectedIDs + rowID

@Composable
internal fun ChiefSelectionToolbar(
    count: Int,
    canForward: Boolean,
    blockedReason: String?,
    onDelete: () -> Unit,
    onForward: () -> Unit,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Surface(modifier.fillMaxWidth(), tonalElevation = 3.dp) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 22.dp, vertical = 6.dp), horizontalArrangement = Arrangement.SpaceBetween) {
            IconButton(onClick = onDelete, enabled = count > 0,
                modifier = Modifier.semantics { contentDescription = "Delete selected messages" }) {
                Icon(Icons.Default.DeleteOutline, "Delete")
            }
            Text(if (blockedReason != null) blockedReason else if (count == 1) "1 selected" else "$count selected",
                Modifier.weight(1f).padding(horizontal = 6.dp, vertical = 12.dp))
            Row {
                IconButton(onClick = onForward, enabled = count > 0 && canForward,
                    modifier = Modifier.semantics { contentDescription = "Forward selected messages" }) {
                    Icon(Icons.Default.Forward, "Forward")
                }
                IconButton(onClick = onCancel,
                    modifier = Modifier.semantics { contentDescription = "Cancel selection" }) {
                    Icon(Icons.Default.Close, "Cancel")
                }
            }
        }
    }
}
