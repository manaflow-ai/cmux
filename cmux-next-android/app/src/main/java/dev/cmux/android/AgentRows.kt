package dev.cmux.android

import android.graphics.BitmapFactory
import android.util.Base64
import androidx.compose.foundation.*
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal enum class AgentAction {
    COPY, SHARE, MORE, REPLY, RETRY, REVIEW, APPROVE, DENY, VIEW, THREAD, ATTACHMENT
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun AgentMessage(
    row: AgentRow,
    query: String,
    bookmarked: Boolean,
    reply: String?,
    act: (AgentAction) -> Unit,
    answer: (Map<String, AgentAnswer>) -> Unit,
    open: (String) -> Unit = {},
    preview: (String) -> Unit = {},
) {
    val palette = MaterialTheme.colorScheme
    val dark = palette.background.luminance() < .5f
    val surface = if (dark) Color(0xff1c1c1e) else Color(0xfff2f2f7)
    val muted = palette.onSurfaceVariant
    val card = Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(surface)
    // Long presses belong to the text selection handles. A tap opens the row actions.
    val more = Modifier.clickable(
        interactionSource = remember { MutableInteractionSource() }, indication = null,
        onClickLabel = "Message actions", onClick = { act(AgentAction.MORE) },
    )
    val sender = row.sender?.takeIf { it.isNotBlank() }
    val from = if (sender == null) Modifier else Modifier.semantics {
        contentDescription = "From $sender: ${row.text}"
    }
    Column(Modifier.fillMaxWidth().then(from).testTag("agent.row.${row.id}")) {
        if (sender != null) {
            val tone = remember(sender) {
                val hash = sender.fold(2166136261u) { value, ch -> (value xor ch.code.toUInt()) * 16777619u }
                listOf(Color(0xff3fb950), Color(0xffa371f7), Color(0xffd29922), Color(0xff39c5cf), Color(0xffdb61a2))[(hash % 5u).toInt()]
            }
            Row(Modifier.padding(bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                Spacer(Modifier.size(10.dp).background(tone, CircleShape))
                Text(sender, Modifier.padding(start = 6.dp), color = muted, fontSize = 14.sp, fontWeight = FontWeight.Medium)
            }
        }
        if (bookmarked) Icon(Icons.Outlined.Bookmark, "Bookmarked", Modifier.size(17.dp), tint = palette.primary)
        if (reply != null) {
            Text(
                reply, Modifier.fillMaxWidth().clickable { act(AgentAction.THREAD) }.padding(bottom = 6.dp),
                maxLines = 2, overflow = TextOverflow.Ellipsis, color = muted, fontSize = 14.sp,
            )
        }
        if (row.attachments.isNotEmpty()) {
            Row(
                Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(bottom = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
            ) {
                row.attachments.forEach {
                    Row(
                        Modifier.clip(RoundedCornerShape(12.dp)).background(surface)
                            .clickable { act(AgentAction.ATTACHMENT) }.padding(12.dp),
                    ) {
                        Icon(Icons.Outlined.AttachFile, null, Modifier.size(18.dp))
                        Text(it, Modifier.widthIn(max = 200.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        }
        when (row.kind) {
            AgentRowKind.PROMPT -> AgentSelection(Modifier.align(if (sender == null) Alignment.End else Alignment.Start)) {
                val bubble = if (dark) Color(0xff29292b) else Color(0xffededee)
                Text(
                    row.text,
                    Modifier.padding(start = if (sender == null) 20.dp else 0.dp).clip(RoundedCornerShape(21.dp))
                        .background(if (query.isNotEmpty() && row.text.contains(query, true)) palette.primary.copy(.25f) else bubble)
                        .then(more).padding(horizontal = 16.dp, vertical = 10.dp),
                    fontSize = 17.sp, lineHeight = 22.sp,
                )
            }
            AgentRowKind.RESPONSE -> AgentMarkdown(row.text, Modifier.fillMaxWidth().then(more), query, open, preview)
            AgentRowKind.QUESTION -> {
                if (row.resolved != null) {
                    Text(row.resolved, card.then(more).padding(16.dp))
                } else {
                    AgentQuestionCard(row, submit = answer)
                    if (row.rejectOptionId != null) {
                        TextButton(onClick = { act(AgentAction.DENY) }, modifier = Modifier.align(Alignment.End)) {
                            Text("Decline")
                        }
                    }
                }
            }
            AgentRowKind.NOTICE -> {
                var expanded by rememberSaveable(row.id) { mutableStateOf(false) }
                val fold = if (row.detail.isBlank()) more else Modifier.clickable(
                    interactionSource = remember { MutableInteractionSource() }, indication = null,
                    onClickLabel = if (expanded) "Hide reply" else "Show reply",
                ) { expanded = !expanded }
                Text(row.text, Modifier.align(Alignment.CenterHorizontally).then(fold).padding(vertical = 8.dp),
                    color = muted, fontSize = 13.sp)
                if (expanded && row.detail.isNotBlank()) {
                    AgentMarkdown(row.detail, Modifier.fillMaxWidth(), query, open, preview)
                }
            }
            AgentRowKind.EDIT -> {
                Column(card.clickable { act(AgentAction.REVIEW) }) {
                    Row(
                        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(Icons.Outlined.Difference, null, Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("1 file changed", fontSize = 15.sp, fontWeight = FontWeight.Medium)
                        Spacer(Modifier.width(8.dp))
                        ChangeCount(row)
                        Spacer(Modifier.weight(1f))
                        Text("Review", fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
                        Icon(Icons.Outlined.ChevronRight, null, Modifier.size(17.dp), tint = muted)
                    }
                    HorizontalDivider(Modifier.padding(horizontal = 16.dp), color = muted.copy(.15f))
                    Row(
                        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(Icons.Outlined.InsertDriveFile, null, Modifier.size(16.dp), tint = muted)
                        Spacer(Modifier.width(10.dp))
                        Text(
                            row.text, Modifier.weight(1f).padding(end = 6.dp), fontFamily = FontFamily.Monospace,
                            fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                        ChangeCount(row)
                    }
                }
            }
            AgentRowKind.TOOL, AgentRowKind.SUBAGENT -> {
                var expanded by rememberSaveable(row.id) { mutableStateOf(false) }
                Column(card) {
                    Row(
                        Modifier.fillMaxWidth().combinedClickable(
                            interactionSource = remember { MutableInteractionSource() }, indication = null,
                            onClick = { expanded = !expanded }, onLongClick = { act(AgentAction.MORE) },
                        ).padding(14.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(
                            if (row.kind == AgentRowKind.SUBAGENT) Icons.Outlined.AccountTree else Icons.Outlined.Terminal,
                            null, Modifier.size(18.dp), tint = muted,
                        )
                        Spacer(Modifier.width(10.dp))
                        Text(row.text, Modifier.weight(1f))
                        if (row.kind == AgentRowKind.SUBAGENT && !row.resolved.isNullOrBlank()) {
                            Text(row.resolved, Modifier.padding(horizontal = 6.dp), color = muted, fontSize = 13.sp)
                        }
                        Icon(
                            if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore,
                            if (expanded) "Hide output" else "Show output", tint = muted,
                        )
                    }
                    if (row.toolImages.isNotEmpty()) AgentToolImages(row.toolImages, expanded)
                    if (expanded) {
                        val child = row.kind == AgentRowKind.SUBAGENT
                        val wrap = LocalPrefs.current.getBoolean("wrapCode", false)
                        AgentSelection {
                            Column(Modifier.padding(horizontal = 14.dp)) {
                                for (body in listOfNotNull(row.toolCommand, row.detail).filter(String::isNotBlank)) {
                                    Text(
                                        body.take(4096),
                                        (if (wrap) Modifier.fillMaxWidth() else Modifier.agentHorizontalScroll("agent.output.scroll"))
                                            .padding(vertical = 6.dp),
                                        fontFamily = FontFamily.Monospace, fontSize = 13.sp, softWrap = wrap,
                                    )
                                }
                            }
                        }
                        if (!child && row.detail.isBlank() && row.toolImages.isEmpty()) {
                            Text("No output", Modifier.padding(14.dp), color = muted, fontSize = 13.sp)
                        }
                        if (child || row.detail.isNotBlank()) {
                            TextButton(onClick = { act(AgentAction.VIEW) }) {
                                Text(if (child) "Open subagent" else "Full output")
                            }
                        }
                    }
                }
            }
            AgentRowKind.FAILED -> {
                Row(card.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(row.text, Modifier.weight(1f), color = palette.error)
                    TextButton(onClick = { act(AgentAction.RETRY) }) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                }
            }
            AgentRowKind.PERMISSION -> {
                Column(card.padding(16.dp)) {
                    Text(row.text, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
                    SelectionContainer {
                        Text(row.detail, Modifier.padding(vertical = 10.dp), fontFamily = FontFamily.Monospace)
                    }
                    if (row.resolved != null) {
                        Text(row.resolved, color = muted)
                    } else {
                        val canAllow = row.permissionId == null || row.allowOptionId != null
                        val canDeny = row.permissionId == null || row.rejectOptionId != null
                        if (!canAllow && !canDeny) Text("Review this request on your Mac.", color = muted)
                        Row(
                            Modifier.horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            if (canAllow) Button(onClick = { act(AgentAction.APPROVE) }) { Text("Allow once") }
                            if (canDeny) {
                                OutlinedButton(onClick = { act(AgentAction.DENY) }) { Text("Deny") }
                                IconButton(onClick = { act(AgentAction.REPLY) }) {
                                    Icon(Icons.Outlined.Reply, "Reply instead")
                                }
                            }
                        }
                    }
                }
            }
        }
        if (row.duration != null) {
            Row(
                Modifier.fillMaxWidth().padding(top = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = { act(AgentAction.COPY) }) {
                    Icon(Icons.Outlined.ContentCopy, "Copy", Modifier.size(19.dp), tint = muted)
                }
                IconButton(onClick = { act(AgentAction.SHARE) }) {
                    Icon(Icons.Outlined.IosShare, "Share", Modifier.size(19.dp), tint = muted)
                }
                IconButton(onClick = { act(AgentAction.MORE) }) {
                    Icon(Icons.Outlined.MoreHoriz, stringResource(R.string.ios_chief_mobile_chief_menu_more), Modifier.size(19.dp), tint = muted)
                }
                Spacer(Modifier.weight(1f))
                Text(row.duration, color = muted.copy(.65f), fontSize = 13.sp)
            }
        }
    }
}

/** Compressed tool images are already size-limited by AgentRecords. Bound decoded pixels too. */
private fun decodeAgentImage(image: AgentToolImage): android.graphics.Bitmap? {
    val bytes = try { Base64.decode(image.data, Base64.DEFAULT) } catch (_: IllegalArgumentException) { return null }
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    if (options.outMimeType != image.mimeType || options.outWidth !in 1..32768 || options.outHeight !in 1..32768) return null
    options.inJustDecodeBounds = false
    while (maxOf(options.outWidth, options.outHeight) / options.inSampleSize.coerceAtLeast(1) > 1536) {
        options.inSampleSize = 2 * options.inSampleSize.coerceAtLeast(1)
    }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}

@Composable
private fun AgentToolImages(images: List<AgentToolImage>, expanded: Boolean) {
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 14.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        images.take(if (expanded) images.size else 1).forEachIndexed { index, image ->
            key(image) {
                val bitmap by produceState<androidx.compose.ui.graphics.ImageBitmap?>(null, image) {
                    value = withContext(Dispatchers.Default) { decodeAgentImage(image)?.asImageBitmap() }
                }
                var full by remember { mutableStateOf(false) }
                val label = "Tool image ${index + 1}"
                bitmap?.let { picture ->
                    Image(picture, label, Modifier.size(96.dp).clip(RoundedCornerShape(12.dp)).clickable { full = true })
                    if (full) Dialog(onDismissRequest = { full = false },
                        properties = DialogProperties(usePlatformDefaultWidth = false)) {
                        Box(Modifier.fillMaxSize().background(Color.Black).safeDrawingPadding()) {
                            Image(picture, "Expanded tool image", Modifier.fillMaxSize())
                            IconButton(onClick = { full = false }, modifier = Modifier.align(Alignment.TopEnd)
                                .background(Color.Black.copy(.6f), CircleShape)) {
                                Icon(Icons.Outlined.Close, "Close tool image", tint = Color.White)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ChangeCount(row: AgentRow) {
    Text("+${row.inserted}", fontSize = 13.sp, color = Color(0xff23ad50))
    Text(" −${row.removed}", fontSize = 13.sp, color = Color(0xfff04136))
}
