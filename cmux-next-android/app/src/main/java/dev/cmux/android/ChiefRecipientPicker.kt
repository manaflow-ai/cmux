package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.ui.unit.sp
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.launch
import java.text.Normalizer
import java.util.Locale

/** Contacts-sheet projection used by New Message. It keeps agent tabs and Chiefs
 * in the same directory, while stable folded initials make the side index
 * work for accented names. */
internal data class ChiefRecipientSection(val letter: String, val entries: List<HomeRecipient>)

private fun recipientFold(value: String): String =
    Normalizer.normalize(value.trim().lowercase(Locale.ROOT), Normalizer.Form.NFD)
        .replace(Regex("\\p{M}+"), "")

internal fun chiefRecipientSections(
    contacts: List<HomeRecipient>,
    query: String = "",
    excluding: Set<String> = emptySet(),
): List<ChiefRecipientSection> {
    val needle = recipientFold(query)
    return contacts.asSequence()
        .filterNot { it.id in excluding }
        .filter { needle.isEmpty() || needle in recipientFold(it.name) || needle in recipientFold(it.detail) }
        .sortedWith(compareBy<HomeRecipient>({ recipientFold(it.name) }, { recipientFold(it.detail) }, { it.id }))
        .groupBy { recipientFold(it.name).firstOrNull()?.uppercaseChar()?.toString() ?: "#" }
        .toSortedMap(compareBy { if (it == "#") "{" else it })
        .map { (letter, entries) -> ChiefRecipientSection(letter, entries) }
}

internal fun chiefRecipientIndex(sections: List<ChiefRecipientSection>): List<String> =
    ('A'..'Z').map(Char::toString) + sections.firstOrNull { it.letter == "#" }?.let { listOf("#") }.orEmpty()

private fun sectionRowIndex(sections: List<ChiefRecipientSection>, letter: String): Int? {
    var index = 0
    sections.forEach { section ->
        if (section.letter == letter) return index
        index += 1 + section.entries.size
    }
    return null
}

/** Full-height sheet matching iOS Contacts. It is deliberately a child dialog
 * with explicit focus restoration, so returning from Contacts leaves a typed
 * recipient or message and reopens the software keyboard. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChiefRecipientPickerSheet(
    contacts: List<HomeRecipient>,
    selectedIds: Set<String>,
    onPick: (HomeRecipient) -> Unit,
    onDismiss: () -> Unit,
) {
    var query by remember { mutableStateOf("") }
    val sections = remember(contacts, selectedIds, query) {
        chiefRecipientSections(contacts, query, selectedIds)
    }
    val list = rememberLazyListState()
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    val letters = remember(sections) { chiefRecipientIndex(sections) }
    LaunchedEffect(query) { list.scrollToItem(0) }
    fun jump(letter: String) {
        sectionRowIndex(sections, letter)?.let { row ->
            scope.launch { list.scrollToItem(row) }
        }
    }
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Surface(Modifier.fillMaxSize().testTag("recipient.contacts.sheet"), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize()) {
                TopAppBar(
                    title = { Text("Contacts") },
                    navigationIcon = {
                        IconButton(onClick = onDismiss, modifier = Modifier.testTag("recipient.contacts.back")) {
                            Icon(Icons.Default.ArrowBack, "Back")
                        }
                    },
                    actions = {
                        IconButton(onClick = onDismiss, modifier = Modifier.testTag("recipient.contacts.close")) {
                            Icon(Icons.Default.Close, "Close")
                        }
                    },
                )
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.Search, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    TextField(
                        value = query,
                        onValueChange = { query = it },
                        modifier = Modifier.fillMaxWidth().testTag("recipient.contacts.search"),
                        singleLine = true,
                        placeholder = { Text("Search contacts") },
                    )
                }
                Row(Modifier.fillMaxSize()) {
                    LazyColumn(
                        state = list,
                        modifier = Modifier.weight(1f).fillMaxHeight().testTag("recipient.contacts.list"),
                        contentPadding = PaddingValues(start = 16.dp, end = 10.dp, bottom = 24.dp),
                    ) {
                        sections.forEach { section ->
                            item(key = "header/${section.letter}") {
                                Text(section.letter, Modifier.fillMaxWidth().padding(top = 12.dp, bottom = 4.dp),
                                    color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold)
                            }
                            items(section.entries, key = { "contact/${it.id}" }) { contact ->
                                Row(
                                    Modifier.fillMaxWidth().testTag("recipient.contacts.${contact.id}")
                                        .clickable { onPick(contact) }.padding(vertical = 8.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Box(Modifier.size(38.dp).background(MaterialTheme.colorScheme.surfaceVariant, CircleShape), contentAlignment = Alignment.Center) {
                                        Text(contact.name.firstOrNull()?.uppercase() ?: "?", fontWeight = FontWeight.SemiBold)
                                    }
                                    Column(Modifier.padding(start = 12.dp)) {
                                        Text(contact.name, maxLines = 1, overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.Medium)
                                        Text(contact.detail, maxLines = 1, overflow = TextOverflow.Ellipsis, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                            }
                        }
                        if (sections.isEmpty()) item { Text("No contacts", Modifier.padding(24.dp), color = MaterialTheme.colorScheme.onSurfaceVariant) }
                    }
                    Column(
                        Modifier.width(32.dp).fillMaxHeight().padding(vertical = 8.dp)
                            .pointerInput(sections) {
                                var previous = -1
                                fun scrub(y: Float) {
                                    val index = (letters.size * y / size.height.coerceAtLeast(1)).toInt()
                                        .coerceIn(letters.indices)
                                    if (index != previous) jump(letters[index])
                                    previous = index
                                }
                                detectVerticalDragGestures(
                                    onDragStart = { previous = -1; scrub(it.y) },
                                    onVerticalDrag = { change, _ -> change.consume(); scrub(change.position.y) },
                                )
                            },
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        letters.forEach { letter ->
                            Box(
                                Modifier.weight(1f).fillMaxWidth().testTag("recipient.contacts.index.$letter")
                                    .semantics { contentDescription = "Jump to $letter" }
                                    .clickable { jump(letter) },
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(letter, fontSize = 11.sp, lineHeight = 12.sp, maxLines = 1,
                                    fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.primary)
                            }
                        }
                    }
                }
            }
        }
    }
}
