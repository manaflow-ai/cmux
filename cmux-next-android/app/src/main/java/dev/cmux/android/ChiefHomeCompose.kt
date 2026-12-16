package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.zIndex
import androidx.compose.ui.input.key.*
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** One draft, owned by the current account, team, Mac and New Message sheet.
 * The directory and live thread share it until the sheet closes. */
internal class ChiefHomeComposition(
    val draft: MutableState<TextFieldValue>,
    val attachment: MutableState<String?>,
    val primary: Boolean,
    val embedded: Boolean,
    val submitted: () -> Unit,
)

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ColumnScope.ChiefHomeCompose(
    start: String,
    contacts: List<HomeRecipient>,
    loading: Boolean,
    notice: String?,
    retry: () -> Unit,
    onBack: () -> Unit,
    choose: (String, String, String) -> Unit,
    sentTo: HomeRecipient?,
    promote: (HomeRecipient) -> Unit,
    menu: () -> Unit,
    open: (String) -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val demo = LocalDemo.current
    val density = LocalDensity.current
    var top by remember { mutableIntStateOf(0) }
    var bottom by remember { mutableIntStateOf(0) }
    var refusal by remember { mutableStateOf(false) }
    val toFocus = remember { FocusRequester() }
    val messageFocus = remember { FocusRequester() }
    var focusTarget by remember { mutableStateOf("to") }
    var contactsSheet by remember { mutableStateOf(demo && start == "chief-compose-picker") }
    var input by remember { mutableStateOf(if (demo && start == "chief-compose-agent") "Refactor" else "") }
    val draft = remember { mutableStateOf(TextFieldValue()) }
    val attachment = remember { mutableStateOf<String?>(null) }
    var tokens by remember {
        mutableStateOf(if (!demo) emptyList() else when (start) {
            "chief-compose-invalid" -> listOf(HomeToken("Unknown", null))
            "chief-compose-multiple" -> listOf(HomeToken("Chief", "main"), HomeToken("Build", "build"))
            "chief-compose-picked" -> listOf(HomeToken("Chief", "main"))
            else -> emptyList()
        })
    }
    val selectedIds = tokens.mapNotNull { it.id }.toSet()
    val matches = remember(contacts, input, selectedIds) {
        homeSuggestions(contacts, input, selectedIds, false)
    }
    val issue = homeRecipientIssue(tokens, contacts)
    val editing = input.isNotBlank() || tokens.isEmpty()
    val target = homeComposeRecipient(tokens, contacts, editing, sentTo)
    fun add(token: HomeToken) {
        if (token !in tokens) tokens = tokens + token
        input = ""
        contactsSheet = false
        refusal = false
    }
    fun resolve(text: String) {
        if (text.isBlank()) return
        val found = homeResolve(contacts, text)
        add(if (found == null) HomeToken(text.trim(), null) else HomeToken(found.name, found.id))
    }
    fun remove(token: HomeToken) {
        tokens = tokens - token
        if (token.id == null) input = token.label
    }
    var restoreFocus by remember { mutableStateOf(false) }
    fun dismissContacts() {
        contactsSheet = false
        restoreFocus = true
    }
    // Request focus in the parent window only once the dialog has been disposed.
    LaunchedEffect(contactsSheet, restoreFocus, sentTo) {
        if (restoreFocus && !contactsSheet && sentTo == null) {
            restoreFocus = false
            if (focusTarget == "message" && (target == null || target.agent)) messageFocus.requestFocus()
            else toFocus.requestFocus()
        }
    }
    if (sentTo == null) {
        BackHandler(contactsSheet) { dismissContacts() }
        Column(Modifier.fillMaxWidth().zIndex(1f).onSizeChanged { top = it.height }
            .background(Brush.verticalGradient(listOf(palette.background, palette.background.copy(alpha = .94f))))) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Spacer(Modifier.width(48.dp))
                Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
                    Text("New Message", fontWeight = FontWeight.SemiBold, fontSize = 18.sp)
                }
                IconButton(onClick = onBack) { Icon(Icons.Filled.Close, stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
            }
            HorizontalDivider()
            Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("To:", color = palette.onSurfaceVariant)
                FlowRow(
                    Modifier.weight(1f).heightIn(max = 120.dp).verticalScroll(rememberScrollState()).padding(6.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp), verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    tokens.forEach { token ->
                        val tint = if (token.id == null || contacts.none { it.id == token.id }) palette.error else palette.primary
                        Row(
                            Modifier.background(tint.copy(alpha = .12f), RoundedCornerShape(7.dp))
                                .clickable(onClickLabel = "Remove recipient") { remove(token) }
                                .padding(horizontal = 7.dp, vertical = 5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(token.label, Modifier.widthIn(max = 160.dp), color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Icon(Icons.Filled.Close, null, Modifier.size(15.dp), tint = tint)
                        }
                    }
                    BasicTextField(
                        value = input,
                        onValueChange = { text ->
                            val parts = text.split(',', ';', '\n')
                            parts.dropLast(1).forEach { resolve(it) }
                            input = parts.last()
                        },
                        modifier = Modifier.widthIn(min = 80.dp).weight(1f).padding(vertical = 6.dp).testTag("compose.to")
                            .focusRequester(toFocus).onFocusChanged { if (it.isFocused) focusTarget = "to" }
                            .semantics { contentDescription = "Recipients" }
                            .onPreviewKeyEvent {
                                if (it.type == KeyEventType.KeyDown && it.key == Key.Backspace &&
                                    input.isEmpty() && tokens.isNotEmpty()) {
                                    remove(tokens.last())
                                    true
                                } else false
                            },
                        textStyle = MaterialTheme.typography.bodyLarge.copy(color = palette.onBackground),
                        cursorBrush = SolidColor(palette.primary),
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(onDone = { resolve(input) }),
                    )
                }
                IconButton(onClick = { contactsSheet = true }, modifier = Modifier.testTag("compose.contacts")) {
                    Icon(Icons.Filled.AddCircleOutline, "All recipients", tint = palette.primary)
                }
            }
            HorizontalDivider()
            ChiefHomeStatus(loading, notice, retry)
            if (!loading && (tokens.isNotEmpty() || refusal) && issue != null) {
                Text(issue, Modifier.testTag("compose.notice").padding(horizontal = 16.dp, vertical = 8.dp), color = palette.error, fontSize = 14.sp)
            }
        }
    }
    if (contactsSheet && sentTo == null) {
        ChiefRecipientPickerSheet(
            contacts = contacts,
            selectedIds = selectedIds,
            onPick = { add(HomeToken(it.name, it.id)); dismissContacts() },
            onDismiss = ::dismissContacts,
        )
    }
    // Keep the same session, stream and outbox alive after the first accepted send.
    if (target != null && !target.agent) {
        Box(Modifier.fillMaxWidth().weight(1f).testTag("compose.existing")) {
            ChiefConversation(
                "chief", target.id.takeUnless { target.main }, target.name, draft.value.text, menu, open,
                composition = ChiefHomeComposition(
                    draft, attachment, target.main, embedded = sentTo == null,
                    submitted = { promote(target) },
                ),
            )
        }
        return
    }
    if (editing) {
        // Only the rows move under the header and message bar. Measure both
        // edges so wrapped addresses, notices and the IME adjust the resting gaps.
        LazyColumn(
            modifier = Modifier.fillMaxWidth().weight(1f).layout { child, constraints ->
                val height = constraints.maxHeight + top + bottom
                val rows = child.measure(constraints.copy(minHeight = height, maxHeight = height))
                layout(rows.width, constraints.maxHeight) { rows.placeRelative(0, -top) }
            }.testTag("compose.suggestions"),
            contentPadding = with(density) {
                PaddingValues(16.dp, top.toDp() + 12.dp, 16.dp, bottom.toDp() + 12.dp)
            },
        ) {
            if (input.isBlank() && matches.isNotEmpty()) item {
                Text("Chiefs", color = palette.onSurfaceVariant, fontWeight = FontWeight.Medium)
            }
            items(matches, key = { it.id }) { contact ->
                Row(
                    Modifier.fillMaxWidth().testTag("compose.recipient").clickable { add(HomeToken(contact.name, contact.id)) }.padding(vertical = 9.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Box(Modifier.size(42.dp).background(palette.onSurfaceVariant.copy(alpha = .22f), CircleShape),
                        contentAlignment = Alignment.Center) {
                        if (contact.agent) Icon(Icons.Filled.Terminal, null, Modifier.size(21.dp))
                        else {
                            val avatar = if (contact.main) LocalChiefInbox.current?.session?.engine?.avatar else null
                            Text(avatar ?: homeInitials(contact.name), fontSize = 19.sp, fontWeight = FontWeight.SemiBold)
                        }
                    }
                    Column(Modifier.padding(start = 12.dp)) {
                        Text(contact.name, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(contact.detail, color = palette.onSurfaceVariant, fontSize = 14.sp, maxLines = 2)
                    }
                }
                HorizontalDivider(Modifier.padding(start = 54.dp))
            }
            if (matches.isEmpty() && !loading && notice == null) item {
                Text(if (input.isBlank()) "No conversations available" else "No matches",
                    Modifier.padding(vertical = 24.dp), color = palette.onSurfaceVariant)
            }
        }
    } else {
        Spacer(Modifier.weight(1f))
        if (target != null && target.preview.isNotBlank()) {
            Text(target.preview, Modifier.padding(horizontal = 16.dp, vertical = 8.dp)
                .background(palette.surface, RoundedCornerShape(20.dp)).padding(14.dp),
                maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
    }
    Column(Modifier.fillMaxWidth().zIndex(1f).onSizeChanged { bottom = it.height }
        .testTag("compose.bar")
        .background(Brush.verticalGradient(listOf(palette.background.copy(alpha = .94f), palette.background)))) {
        var addMenu by remember { mutableStateOf(false) }
        var photos by remember { mutableStateOf(false) }
        var files by remember { mutableStateOf(false) }
        ChiefMediaPicker(photos) { uri ->
            photos = false
            if (uri != null) attachment.value = uri
        }
        ChiefFilePicker(files) { uri ->
            files = false
            if (uri != null) attachment.value = uri
        }
        attachment.value?.let { uri ->
            ChiefMediaPreview(uri) { attachment.value = null }
            if (target?.agent == true) {
                Text("Remove this attachment to continue in the agent chat.",
                    Modifier.padding(horizontal = 16.dp, vertical = 6.dp), color = palette.onSurfaceVariant)
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.Bottom) {
            if (target?.agent != true) Box {
                IconButton(onClick = { addMenu = true }, modifier = Modifier.background(palette.surface, CircleShape)) {
                    Icon(Icons.Filled.Add, "Add")
                }
                DropdownMenu(expanded = addMenu, onDismissRequest = { addMenu = false }) {
                    DropdownMenuItem(text = { Text("Photos and videos") }, onClick = { addMenu = false; photos = true })
                    DropdownMenuItem(text = { Text("Files") }, onClick = { addMenu = false; files = true })
                }
            }
            BasicTextField(
                value = draft.value, onValueChange = { draft.value = it },
                modifier = Modifier.weight(1f).testTag("compose.message").focusRequester(messageFocus)
                    .onFocusChanged { if (it.isFocused) focusTarget = "message" }.background(palette.surface, RoundedCornerShape(22.dp))
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                maxLines = 4,
                textStyle = MaterialTheme.typography.bodyLarge.copy(color = palette.onSurface),
                cursorBrush = SolidColor(palette.primary),
                decorationBox = { inner ->
                    if (draft.value.text.isEmpty()) Text("Message", color = palette.onSurfaceVariant)
                    inner()
                },
            )
            if (target == null && (draft.value.text.isNotBlank() || attachment.value != null)) {
                IconButton(onClick = {
                    if (input.isNotBlank()) resolve(input)
                    else {
                        contactsSheet = false
                        refusal = true
                    }
                }, modifier = Modifier.background(palette.primary, CircleShape)) {
                    Icon(Icons.Filled.ArrowUpward, stringResource(R.string.ios_voice_chieflive_button_send), tint = palette.onPrimary)
                }
            }
        }
        if (target != null && target.agent) Button(
            onClick = { choose(target.id, target.name, draft.value.text) },
            enabled = issue == null && attachment.value == null,
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
        ) {
            Text(if (draft.value.text.isNotEmpty()) "Continue with draft" else "Open agent chat")
        }
    }
}
