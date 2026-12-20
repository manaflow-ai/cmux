package dev.cmux.android

import android.webkit.WebBackForwardList
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.*
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal enum class BrowserDirection { Back, Forward }

internal data class BrowserHistoryPage(val index: Int, val title: String, val url: String)

/** Read only the chosen side, starting with the ordinary tap's destination. */
internal fun browserHistoryPages(
    direction: BrowserDirection,
    size: Int,
    cursor: Int,
    read: (Int) -> BrowserHistoryPage?,
): List<BrowserHistoryPage> {
    if (cursor !in 0 until size) return emptyList()
    val indices = when (direction) {
        BrowserDirection.Back -> cursor - 1 downTo 0
        BrowserDirection.Forward -> cursor + 1 until size
    }
    return indices.mapNotNull(read)
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun BrowserHistoryButton(
    direction: BrowserDirection,
    enabled: Boolean,
    step: () -> Unit,
    pages: (BrowserDirection) -> List<BrowserHistoryPage>,
    visit: (BrowserHistoryPage) -> Unit,
) {
    val back = direction == BrowserDirection.Back
    val name = if (back) "Page Back" else "Page Forward"
    var held by remember { mutableStateOf<List<BrowserHistoryPage>>(emptyList()) }
    val select = rememberMenuAction<BrowserHistoryPage> {
        held = emptyList()
        visit(it)
    }
    Box {
        Box(
            Modifier.size(44.dp, 48.dp).clip(CircleShape).combinedClickable(
                enabled = enabled, role = Role.Button, onClick = step,
                onLongClickLabel = if (back) "Show back history" else "Show forward history",
                onLongClick = { held = pages(direction) },
            ),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                if (back) Icons.AutoMirrored.Filled.KeyboardArrowLeft else Icons.AutoMirrored.Filled.KeyboardArrowRight,
                name,
                tint = if (enabled) LocalContentColor.current else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f),
            )
        }
        DropdownMenu(expanded = held.isNotEmpty(), onDismissRequest = { held = emptyList() }) {
            held.forEach { page ->
                DropdownMenuItem(
                    text = {
                        Column {
                            Text(page.title.ifBlank { "Untitled" }, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(BrowserUrlPolicy.label(page.url), color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 13.sp)
                        }
                    },
                    onClick = { select(page) },
                )
            }
        }
    }
}

@Composable
internal fun BrowserBar(
    state: BrowserState,
    signInAllowed: Boolean,
    back: () -> Unit,
    forward: () -> Unit,
    reload: () -> Unit,
    pages: (BrowserDirection) -> List<BrowserHistoryPage>,
    visit: (BrowserHistoryPage) -> Unit,
    choose: (String) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val capsule = Modifier.height(48.dp).clip(CircleShape).background(colors.surface)
        .border(0.7.dp, colors.onBackground.copy(alpha = 0.08f), CircleShape)
    val density = LocalDensity.current
    var measuredWidth by remember { mutableIntStateOf(0) }
    val maxWidth = if (measuredWidth > 0) with(density) { measuredWidth.toDp() }
        else LocalConfiguration.current.screenWidthDp.dp
    Box(Modifier.fillMaxWidth().onSizeChanged { measuredWidth = it.width }) {
        Row(
            Modifier.fillMaxWidth().testTag("browser.bottomRow")
                .padding(horizontal = if (maxWidth < 370.dp) 12.dp else 34.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(capsule, verticalAlignment = Alignment.CenterVertically) {
                BrowserHistoryButton(BrowserDirection.Back, state.canBack, back, pages, visit)
                BrowserHistoryButton(BrowserDirection.Forward, state.canForward, forward, pages, visit)
            }
            Box(capsule.weight(1f)) {
                Row(Modifier.fillMaxSize(), verticalAlignment = Alignment.CenterVertically) {
                    IconButton({ choose("menu") }, Modifier.width(44.dp)) {
                        Icon(Icons.Default.Sort, "Page Menu", Modifier.size(21.dp))
                    }
                    Text(
                        BrowserUrlPolicy.label(state.url),
                        modifier = Modifier.weight(1f).clickable { choose("address") }.padding(vertical = 8.dp),
                        fontSize = 17.sp, fontWeight = FontWeight.Medium, textAlign = TextAlign.Center,
                        maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                    IconButton(reload, Modifier.width(44.dp)) {
                        if (state.progress in 1..99) Icon(Icons.Default.Close, "Stop")
                        else Icon(Icons.Default.Refresh, "Reload", Modifier.size(22.dp))
                    }
                }
                if (state.progress in 1..99) LinearProgressIndicator(
                    progress = { state.progress / 100f },
                    modifier = Modifier.fillMaxWidth().height(2.dp).align(Alignment.BottomCenter),
                )
                DropdownMenu(expanded = state.panel == "menu", onDismissRequest = { state.panel = null }) {
                    @Composable
                    fun entry(name: String, action: String, icon: ImageVector, enabled: Boolean = true) {
                        DropdownMenuItem(
                            text = { Text(name) }, onClick = { choose(action) }, enabled = enabled,
                            leadingIcon = { Icon(icon, null) },
                        )
                    }
                    entry("Find on Page", "find", Icons.Default.Search)
                    entry("History", "history", Icons.Default.History)
                    HorizontalDivider()
                    val public = BrowserUrlPolicy.isAllowed(state.url)
                    entry("Copy Link", "copy", Icons.Default.ContentCopy, public)
                    entry("Share", "share", Icons.Default.Share, public)
                    entry("Download", "download", Icons.Default.Download, public)
                    HorizontalDivider()
                    entry("Use Mac Sign-in", "signin", Icons.Default.AccountCircle, public && signInAllowed)
                    entry("Mirror from Mac", "mirror", Icons.Default.LaptopMac)
                }
            }
        }
    }
}

@Composable
internal fun BrowserInput(
    find: Boolean,
    value: String,
    update: (String) -> Unit,
    matches: String = "",
    next: (Boolean) -> Unit,
    close: () -> Unit,
) {
    val focus = remember { FocusRequester() }
    val colors = MaterialTheme.colorScheme
    val label = if (find) "Find on Page" else "Search or enter address"
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            Modifier.weight(1f).clip(CircleShape).background(colors.surface).padding(start = 14.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(Icons.Default.Search, null, Modifier.size(18.dp))
            BasicTextField(
                value = value, onValueChange = update, singleLine = true,
                modifier = Modifier.weight(1f).focusRequester(focus).semantics { contentDescription = label },
                textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onSurface),
                cursorBrush = SolidColor(colors.primary),
                keyboardOptions = KeyboardOptions(
                    keyboardType = if (find) KeyboardType.Text else KeyboardType.Uri,
                    imeAction = if (find) ImeAction.Search else ImeAction.Go,
                ),
                keyboardActions = KeyboardActions(onSearch = { next(true) }, onGo = { next(true) }),
                decorationBox = { field ->
                    if (value.isEmpty()) Text(label, color = colors.onSurfaceVariant, maxLines = 1)
                    field()
                },
            )
            if (find && matches.isNotEmpty()) Text(matches, fontSize = 12.sp, color = colors.onSurfaceVariant)
            IconButton({ update("") }) { Icon(Icons.Default.Cancel, "Clear", Modifier.size(18.dp)) }
        }
        if (find) {
            IconButton({ next(false) }, enabled = value.isNotEmpty()) { Icon(Icons.Default.KeyboardArrowUp, "Previous result") }
            IconButton({ next(true) }, enabled = value.isNotEmpty()) { Icon(Icons.Default.KeyboardArrowDown, "Next result") }
        }
        TextButton(close) { Text(if (find) "Done" else stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

@Composable
internal fun BrowserHistory(history: WebBackForwardList?, close: () -> Unit, select: (Int) -> Unit) {
    AlertDialog(
        onDismissRequest = close,
        title = { Text("History") },
        text = {
            if (history == null || history.size == 0) {
                Text("No pages in this tab yet.")
            } else {
                LazyColumn(Modifier.heightIn(max = 420.dp)) {
                    items(history.size) { n ->
                        val index = history.size - n - 1
                        val page = history.getItemAtIndex(index)
                        val offset = index - history.currentIndex
                        Row(
                            Modifier.fillMaxWidth().clickable(enabled = offset != 0) { select(offset) }.padding(vertical = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Column(Modifier.weight(1f)) {
                                Text(page.title.orEmpty().ifBlank { "Untitled" }, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(BrowserUrlPolicy.label(page.url.orEmpty()), color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 13.sp)
                            }
                            if (offset == 0) Icon(Icons.Default.Check, "Current page")
                        }
                    }
                }
            }
        },
        confirmButton = { TextButton(close) { Text("Done") } },
    )
}

@Composable
internal fun BrowserUnavailable(problem: BrowserProblem, url: String, retry: () -> Unit, mirror: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val label = BrowserUrlPolicy.label(url)
    val title = when (problem) {
        BrowserProblem.Profile -> "Separate browser sessions unavailable"
        BrowserProblem.MacOnly -> "$label is on the Mac"
        BrowserProblem.Offline -> "This device can’t reach $label"
        BrowserProblem.Renderer -> "Page unavailable"
        else -> "This device can’t open $label"
    }
    Column(
        Modifier.fillMaxSize().background(colors.background).verticalScroll(rememberScrollState()).padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(
            when (problem) {
                BrowserProblem.Insecure, BrowserProblem.Unsafe -> Icons.Default.Lock
                BrowserProblem.MacOnly, BrowserProblem.File -> Icons.Default.LaptopMac
                else -> Icons.Default.WifiOff
            },
            null, Modifier.size(48.dp), tint = colors.onSurfaceVariant,
        )
        Text(title, fontSize = 22.sp, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
        Text(problem.detail, color = colors.onSurfaceVariant, textAlign = TextAlign.Center)
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            if (problem.retryable) OutlinedButton(retry) { Text("Try Again") }
            OutlinedButton(mirror) { Text("Mirror from Mac") }
        }
    }
}
