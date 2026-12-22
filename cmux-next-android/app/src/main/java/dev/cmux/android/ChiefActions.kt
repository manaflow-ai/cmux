package dev.cmux.android

import androidx.compose.foundation.*
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.*
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlin.math.roundToInt

/** Clamp the lifted bubble and its menu together, including in a short landscape window. */
internal fun chiefMenuTop(anchor: Int?, height: Int, bubble: Int, gap: Int, menu: Int): Int {
    val remaining = (height - bubble - gap - menu).coerceAtLeast(0)
    return anchor?.coerceIn(0, remaining) ?: (remaining / 2)
}

@Composable
private fun ChiefMenuItem(
    title: String, image: ImageVector, description: String = title, enabled: Boolean = true,
    click: () -> Unit,
) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .clickable(enabled = enabled, role = Role.Button, onClick = click)
            .semantics { contentDescription = description }
            .padding(horizontal = 17.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        val tint = LocalContentColor.current.copy(alpha = if (enabled) 1f else .45f)
        Icon(image, null, Modifier.size(21.dp), tint = tint)
        Text(title, Modifier.padding(start = 14.dp), color = tint, fontSize = 17.sp, lineHeight = 21.sp)
    }
}

@Composable
private fun ChiefLiftedActions(
    anchor: Rect?, mine: Boolean, dismiss: () -> Unit,
    preview: @Composable () -> Unit, actions: @Composable ColumnScope.() -> Unit,
) {
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        var origin by remember { mutableStateOf(Offset.Zero) }
        Box(Modifier.fillMaxSize()) {
            Box(Modifier.matchParentSize().clickable(
                interactionSource = remember { MutableInteractionSource() }, indication = null,
                onClickLabel = stringResource(R.string.ios_settings_mobile_signout_confirm_cancel), onClick = dismiss
            ))
            Layout(
                modifier = Modifier.fillMaxSize().safeDrawingPadding().imePadding().padding(14.dp)
                    .onGloballyPositioned { origin = it.positionOnScreen() },
                content = {
                    Box(Modifier.verticalScroll(rememberScrollState())) { preview() }
                    Surface(
                        modifier = Modifier.testTag("chief.messageActions"), shape = RoundedCornerShape(23.dp),
                        color = MaterialTheme.colorScheme.surfaceContainerHigh.copy(alpha = .97f),
                        shadowElevation = 10.dp,
                    ) {
                        Column(Modifier.verticalScroll(rememberScrollState()).padding(vertical = 6.dp), content = actions)
                    }
                },
            ) { children, constraints ->
                val width = constraints.maxWidth
                val height = constraints.maxHeight
                val gap = minOf(12.dp.roundToPx(), height / 8)
                val bubbleMax = minOf(width, 460.dp.roundToPx(), (width * .84f).roundToInt())
                val bubble = children[0].measure(Constraints(
                    maxWidth = bubbleMax, maxHeight = (height - gap) / 2,
                ))
                val menuWidth = minOf(width, 258.dp.roundToPx())
                val menu = children[1].measure(Constraints(
                    minWidth = menuWidth, maxWidth = menuWidth, maxHeight = height - gap - bubble.height,
                ))
                val top = chiefMenuTop(anchor?.let { (it.top - origin.y).roundToInt() }, height, bubble.height, gap, menu.height)
                fun x(w: Int): Int {
                    val edge = if (mine) (anchor?.right ?: (origin.x + width)) - w else anchor?.left ?: origin.x
                    return (edge - origin.x).roundToInt().coerceIn(0, width - w)
                }
                layout(width, height) {
                    bubble.place(x(bubble.width), top)
                    menu.place(x(menu.width), top + bubble.height + gap)
                }
            }
        }
    }
}

/** Keep the held message visible. The contact can retract it while the overlay is open. */
@Composable
internal fun ChiefActions(
    session: ChiefSession,
    row: ChiefBubble,
    anchor: Rect?,
    paint: ChiefColors,
    zoom: Float,
    reply: () -> Unit,
    dismiss: () -> Unit,
    open: (String) -> Unit,
    quote: (String) -> Unit,
    more: () -> Unit,
    translationAvailable: Boolean,
    translation: ChiefTranslationEntry?,
    translate: () -> Unit,
    toggleTranslation: () -> Unit,
) {
    if (row.retracted) return
    val clipboard = LocalClipboardManager.current
    val workspace = remember(row.body) { chiefWorkspaceTarget(row.body) }
    val replyable = row.seq != null || session.demo
    val selectionFocus = remember { FocusRequester() }
    var selection by remember(row.id, row.body) { mutableStateOf<TextFieldValue?>(null) }
    var edit by remember(row.id, row.body) { mutableStateOf<TextFieldValue?>(null) }
    val editing = edit
    val colors = MaterialTheme.colorScheme
    val fallback = if (row.mine) Color(0xff1696fa) else if (colors.background.luminance() < .5f) Color(0xff262628) else Color(0xffe9e9eb)
    val bubble = paint.bubble(row.mine, fallback)
    val ink = paint.text(row.mine, bubble, if (row.mine) Color.White else colors.onBackground)
    val style = TextStyle(fontSize = (17 * zoom).sp, lineHeight = (21 * zoom).sp, color = ink, letterSpacing = (-.23).sp)
    val selected = selection
    fun copy(text: String) { clipboard.setText(AnnotatedString(text)); dismiss() }
    ChiefLiftedActions(anchor, row.mine, dismiss, preview = {
        Surface(color = bubble, shape = RoundedCornerShape(21.dp)) {
            Box(Modifier.padding(horizontal = 14.dp, vertical = 9.dp)) {
                when {
                    editing != null -> {
                        BasicTextField(
                            editing, { edit = it }, modifier = Modifier.focusRequester(selectionFocus)
                                .testTag("chief.editText").widthIn(min = 140.dp),
                            textStyle = style, cursorBrush = androidx.compose.ui.graphics.SolidColor(ink),
                        )
                        LaunchedEffect(row.id) { selectionFocus.requestFocus() }
                    }
                    selected != null -> {
                        BasicTextField(selected, { selection = it }, readOnly = true,
                            modifier = Modifier.focusRequester(selectionFocus).testTag("chief.selectedText"),
                            textStyle = style)
                        LaunchedEffect(row.id) { selectionFocus.requestFocus() }
                    }
                    row.body.isNotEmpty() -> Text(chiefText(row.body), style = style)
                    row.attachment != null -> ChiefMediaPreview(row.attachment, onClear = null)
                    else -> Text("Attachment", style = style)
                }
            }
        }
    }) {
        if (editing != null) {
            val text = editing.text.trim()
            ChiefMenuItem(
                "Save", Icons.Default.Check, "Save edit",
                enabled = text.isNotEmpty() && text != row.body && text.toByteArray().size <= 256 * 1024 && session.canEdit(row),
            ) {
                session.edit(row, text)
                dismiss()
            }
            ChiefMenuItem(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel), Icons.Default.Close) { dismiss() }
        } else if (selected != null) {
            val range = selected.selection
            val text = selected.text.substring(range.min, range.max)
            ChiefMenuItem("Copy", Icons.Default.ContentCopy, enabled = text.isNotEmpty()) { copy(text) }
            if (replyable) ChiefMenuItem("Reply with Selection", Icons.AutoMirrored.Filled.Reply, enabled = text.isNotBlank()) {
                dismiss()
                quote(text)
            }
            ChiefMenuItem("Select All", Icons.Default.SelectAll) {
                selection = selected.copy(selection = TextRange(0, selected.text.length))
            }
        } else {
            if (replyable) ChiefMenuItem("Reply", Icons.AutoMirrored.Filled.Reply, "Reply to message") { dismiss(); reply() }
            if (row.retry) ChiefMenuItem("Try Again", Icons.Default.Refresh, "Try sending again") { session.retry(row); dismiss() }
            if (session.canEdit(row)) ChiefMenuItem("Edit", Icons.Default.Edit) {
                edit = TextFieldValue(row.body, TextRange(row.body.length))
            }
            if (session.canUnsend(row)) ChiefMenuItem("Undo Send", Icons.Default.Undo, "Undo send") {
                session.retract(row)
                dismiss()
            }
            HorizontalDivider(Modifier.padding(vertical = 5.dp))
            if (row.body.isNotEmpty()) {
                ChiefMenuItem("Copy", Icons.Default.ContentCopy, "Copy message") { copy(row.body) }
                if (translation?.phase == ChiefTranslationPhase.TRANSLATED) {
                    val title = if (translation.showsOriginal) "View Translation" else "Show Original"
                    ChiefMenuItem(title, Icons.Default.Translate, title) { dismiss(); toggleTranslation() }
                } else if (translationAvailable) {
                    ChiefMenuItem("Translate", Icons.Default.Translate, "Translate message") { dismiss(); translate() }
                }
                ChiefMenuItem("Select", Icons.Default.SelectAll) {
                    selection = TextFieldValue(row.body, TextRange(0, row.body.length))
                }
            }
            ChiefMenuItem("More…", Icons.Default.MoreHoriz, "More actions") {
                dismiss()
                more()
            }
            if (workspace != null) ChiefMenuItem("Open Workspace", Icons.Default.Workspaces, "Open workspace $workspace") {
                dismiss()
                open(workspace)
            }
        }
    }
}

/** A workspace target encoded in a Chief demo message or link preview. */
internal fun chiefWorkspaceTarget(body: String): String? {
    // A partial match before a slash, query or fragment would open another
    // workspace than the link describes. Only accept the complete safe id.
    val target = Regex("""(?:^|[\s(])(?:cmux://workspace/|workspace:)([A-Za-z0-9_~-][A-Za-z0-9._~-]{0,255})(?=\s|[),]|$)""")
        .find(body)?.groupValues?.get(1)
    if (target != null) return "workspace:$target"
    if ("cmux-next-ios" in body && "workspace:" !in body && "cmux://" !in body) return "workspace:cmux-next-ios"
    return null
}
