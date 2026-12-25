package dev.cmux.android

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import java.util.Locale

internal data class ChiefRecipientSection(val letter: String, val entries: List<HomeRecipient>)

internal val chiefRecipientIndex = "ABCDEFGHIJKLMNOPQRSTUVWXYZ#".map(Char::toString)

// ComposeContactPickerController.sortKey skips short honorifics, then uses
// the second remaining word. The To field owns text search separately.
internal fun chiefRecipientSortKey(name: String): String =
    (name.split(' ').filter { it.isNotEmpty() && (!it.endsWith('.') || it.length > 3) }
        .getOrNull(1) ?: name).uppercase(Locale.ROOT)

internal fun chiefRecipientSections(
    contacts: List<HomeRecipient>,
    excluding: Set<String> = emptySet(),
): List<ChiefRecipientSection> {
    val sections = mutableListOf<ChiefRecipientSection>()
    var entries = mutableListOf<HomeRecipient>()
    // The iOS sort is stable. Two Builders with equal display names keep
    // the directory's order even when their activity labels change.
    val ordered = contacts.asSequence().filterNot { it.id in excluding }
        .map { it to chiefRecipientSortKey(it.name) }.sortedBy { it.second }
    for ((contact, key) in ordered) {
        val letter = if (key.isNotEmpty() && Character.isLetter(key.codePointAt(0))) {
            key.substring(0, key.offsetByCodePoints(0, 1))
        } else "#"
        if (sections.lastOrNull()?.letter != letter) {
            entries = mutableListOf()
            sections += ChiefRecipientSection(letter, entries)
        }
        entries += contact
    }
    return sections
}

/** Like UITableView's sectionForSectionIndexTitle, a missing letter lands
 * on the preceding section, or the first if no letter precedes it. */
internal fun chiefRecipientIndexRow(sections: List<ChiefRecipientSection>, letter: String): Int? {
    if (sections.isEmpty()) return null
    var row = 0
    var match = 0
    for (section in sections) {
        if (section.letter <= letter) match = row
        row += 1 + section.entries.size
    }
    return match
}

internal fun chiefRecipientInitials(contact: HomeRecipient, avatar: String?): String {
    if (contact.main && !avatar.isNullOrBlank()) return avatar
    if (!contact.agent) return homeInitials(contact.name)
    if (contact.harness == "codex") return "CX"
    val name = contact.name.ifBlank { return "?" }
    val end = name.offsetByCodePoints(0, minOf(2, name.codePointCount(0, name.length)))
    return name.substring(0, end).uppercase(Locale.ROOT)
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
internal fun ChiefRecipientPickerSheet(
    contacts: List<HomeRecipient>,
    selectedIds: Set<String>,
    onPick: (HomeRecipient) -> Unit,
    onDismiss: () -> Unit,
) {
    val sections = remember(contacts, selectedIds) { chiefRecipientSections(contacts, selectedIds) }
    val list = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val avatar = LocalChiefInbox.current?.session?.engine?.avatar
    val colors = MaterialTheme.colorScheme
    val sheet = if (chiefDarkMode) Color(0xff1c1c1e) else colors.background
    val divider = colors.onBackground.copy(alpha = .11f)
    val gradient = Brush.verticalGradient(
        if (chiefDarkMode) listOf(Color(0xff575368), Color(0xff302649))
        else listOf(Color(0xffa9c2e2), Color(0xff737fb9)),
    )
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        shape = RoundedCornerShape(topStart = 36.dp, topEnd = 36.dp),
        containerColor = sheet, contentColor = colors.onBackground, dragHandle = null,
    ) {
        Column(Modifier.fillMaxWidth().fillMaxHeight(.925f).testTag("recipient.contacts.sheet")) {
            Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
                ChiefCircle("Back", Icons.AutoMirrored.Filled.KeyboardArrowLeft, onDismiss,
                    Modifier.align(Alignment.CenterStart).testTag("recipient.contacts.back"))
                Text("Contacts", Modifier.align(Alignment.Center).semantics { heading() },
                    fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
                ChiefCircle("Close", Icons.Default.Close, onDismiss,
                    Modifier.align(Alignment.CenterEnd).testTag("recipient.contacts.close"))
            }
            Box(Modifier.fillMaxSize()) {
                LazyColumn(
                    state = list, modifier = Modifier.fillMaxSize().testTag("recipient.contacts.list"),
                    contentPadding = PaddingValues(bottom = 12.dp),
                ) {
                    sections.forEachIndexed { index, section ->
                        stickyHeader(key = "header/$index/${section.letter}") {
                            Box(Modifier.fillMaxWidth().height(38.dp).background(sheet)) {
                                Text(section.letter, Modifier.padding(start = 18.dp, top = 6.dp).semantics { heading() },
                                    color = colors.onBackground.copy(alpha = .5f), fontSize = 17.sp, lineHeight = 22.sp)
                                HorizontalDivider(Modifier.align(Alignment.BottomCenter).padding(horizontal = 16.dp),
                                    thickness = .5.dp, color = divider)
                            }
                        }
                        itemsIndexed(section.entries, key = { _, contact -> "contact/${contact.id}" }) { row, contact ->
                            Box(Modifier.fillMaxWidth().testTag("recipient.contacts.${contact.id}")
                                .clickable { onPick(contact) }) {
                                Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(start = 16.dp, end = 24.dp),
                                    verticalAlignment = Alignment.CenterVertically) {
                                    Box(Modifier.size(40.dp).background(gradient, CircleShape).clearAndSetSemantics {},
                                        contentAlignment = Alignment.Center) {
                                        Text(chiefRecipientInitials(contact, avatar), color = Color.White,
                                            fontWeight = FontWeight.SemiBold, maxLines = 1, fontSize = 19.sp)
                                    }
                                    val name = remember(contact.name) {
                                        buildAnnotatedString {
                                            append(contact.name)
                                            val key = chiefRecipientSortKey(contact.name)
                                            val start = contact.name.indexOf(key, ignoreCase = true)
                                            if (start >= 0 && key.length < contact.name.length) {
                                                addStyle(SpanStyle(fontWeight = FontWeight.SemiBold), start, start + key.length)
                                            }
                                        }
                                    }
                                    Text(name, Modifier.padding(start = 12.dp), maxLines = 1,
                                        overflow = TextOverflow.Ellipsis, fontSize = 17.sp, lineHeight = 22.sp)
                                }
                                if (row < section.entries.lastIndex) {
                                    HorizontalDivider(Modifier.align(Alignment.BottomCenter).padding(start = 68.dp),
                                        thickness = .5.dp, color = divider)
                                }
                            }
                        }
                    }
                    if (sections.isEmpty()) item {
                        Text("No contacts", Modifier.padding(24.dp), color = colors.onSurfaceVariant)
                    }
                }
                if (sections.isNotEmpty()) {
                    ChiefAlphabetRail(Modifier.align(Alignment.CenterEnd)) { letter ->
                        chiefRecipientIndexRow(sections, letter)?.let { row ->
                            scope.launch { list.scrollToItem(row) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ChiefAlphabetRail(modifier: Modifier, jump: (String) -> Unit) {
    val currentJump by rememberUpdatedState(jump)
    val fontScale = LocalDensity.current.fontScale
    BoxWithConstraints(modifier.width(24.dp).heightIn(max = 378.dp)) {
        // Keep all 27 hit regions on short displays. Thin the drawn labels
        // when there is insufficient space for all of them at this text size.
        val stride = if (maxHeight.value < 324f * fontScale) 2 else 1
        Column(
            Modifier.fillMaxSize().testTag("recipient.contacts.index")
                .pointerInput(Unit) {
                    var previous = -1
                    fun scrub(y: Float) {
                        val index = (chiefRecipientIndex.size * y / size.height.coerceAtLeast(1))
                            .toInt().coerceIn(chiefRecipientIndex.indices)
                        if (index != previous) currentJump(chiefRecipientIndex[index])
                        previous = index
                    }
                    detectVerticalDragGestures(
                        onDragStart = { previous = -1; scrub(it.y) },
                        onVerticalDrag = { change, _ -> change.consume(); scrub(change.position.y) },
                    )
                },
        ) {
            chiefRecipientIndex.forEachIndexed { index, letter ->
                Box(Modifier.weight(1f).fillMaxWidth().testTag("recipient.contacts.index.$letter")
                    .semantics { contentDescription = "Jump to $letter" }
                    .clickable { jump(letter) }, contentAlignment = Alignment.Center) {
                    Text(if (index % stride == 0) letter else "·",
                        fontSize = (11f / fontScale).sp, lineHeight = (12f / fontScale).sp, maxLines = 1,
                        fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.primary)
                }
            }
        }
    }
}
