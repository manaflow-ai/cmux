package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChiefCloudRoute(start: String, onBack: () -> Unit, open: (String) -> Unit) {
    if (!isCloudGallery(BuildConfig.DEBUG, LocalDemo.current, start)) return
    val initial = when {
        start.startsWith("chief-cloud-chats") -> "chats"
        start.startsWith("chief-machines") -> "machines"
        start.startsWith("chief-automations") -> "automations"
        start.startsWith("chief-github") -> "github"
        else -> "cloud"
    }
    var page by rememberSaveable(start) { mutableStateOf(initial) }
    var selected by rememberSaveable(start) {
        mutableStateOf(if (initial in setOf("machines", "automations") && start.endsWith("-detail")) 0 else -1)
    }
    var phase by rememberSaveable(start) { mutableStateOf(start.substringAfterLast('-')) }
    var dialog by rememberSaveable(start) { mutableStateOf<String?>(null) }
    val back: () -> Unit = {
        when {
            page == "chats" && selected >= 0 -> page = "machines"
            selected >= 0 -> selected = -1
            page != initial -> { page = initial; phase = "ready" }
            else -> onBack()
        }
    }
    BackHandler(onBack = back)
    val palette = MaterialTheme.colorScheme
    val machine = galleryMachines.getOrNull(selected)
    val automation = galleryAutomations.getOrNull(selected)
    val title = when (page) {
        "machines" -> machine?.name ?: "Cloud Machines"
        "automations" -> automation?.name ?: "Automations"
        "github" -> "Connect GitHub"
        else -> "Cloud"
    }
    val refresh: () -> Unit = { phase = "ready" }
    val show: (String) -> Unit = { dialog = it }
    Column(Modifier.fillMaxSize().background(palette.background).statusBarsPadding()) {
        if (page == "chats") {
            ChiefCloudChats(if (initial == "chats") start else "chief-cloud-chats", back, open)
            return@Column
        }
        Box(Modifier.fillMaxWidth().padding(horizontal = 8.dp), contentAlignment = Alignment.Center) {
            IconButton(onClick = back, modifier = Modifier.align(Alignment.CenterStart)) {
                Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back")
            }
            Text(title, Modifier.padding(horizontal = 52.dp), fontWeight = FontWeight.SemiBold,
                fontSize = 17.sp, textAlign = TextAlign.Center)
            if (selected < 0 && page != "cloud") {
                IconButton(modifier = Modifier.align(Alignment.CenterEnd), onClick = {
                    if (page == "machines") show("New Cloud Machine") else refresh()
                }) {
                    if (page == "machines") Icon(Icons.Filled.Add, "New Cloud Machine")
                    else Icon(Icons.Filled.Refresh, "Refresh")
                }
            }
        }
        PullToRefreshBox(isRefreshing = false, onRefresh = refresh, modifier = Modifier.weight(1f)) {
            key(page, selected) {
                Column(
                    Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(18.dp),
                    verticalArrangement = Arrangement.spacedBy(20.dp),
                ) {
                    when {
                        phase == "loading" -> {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                CmuxSpinner(Modifier.size(18.dp), strokeWidth = 2.dp)
                                Spacer(Modifier.width(10.dp))
                                Text(when (page) {
                                    "machines" -> "Loading Cloud machines…"
                                    "automations" -> "Loading automations…"
                                    "github" -> "Checking GitHub…"
                                    else -> "Loading Cloud…"
                                })
                            }
                        }
                        phase == "error" && page != "github" -> {
                            val title = when (page) {
                                "machines" -> "Couldn't load Cloud machines"
                                "automations" -> "Couldn't load automations"
                                else -> "Couldn't load Cloud"
                            }
                            Unavailable(title,
                                "Couldn't reach cmux Cloud. Check your connection.", "Try Again", refresh)
                        }
                        page == "cloud" -> Group {
                            Line("Cloud Machines") { page = "machines" }
                            Line("Automations") { page = "automations" }
                            Line("Cloud chats") { page = "chats" }
                            Line("Connect GitHub") { page = "github" }
                        }
                        page == "github" -> {
                            val state = when (phase) {
                                "unavailable" -> "Not available"
                                "connected" -> "Connected"
                                "error" -> "GitHub error"
                                "pending" -> "Finish on GitHub"
                                "reauth" -> "Reconnect needed"
                                else -> "Not connected"
                            }
                            Group {
                                if (phase == "connected") Line("Connect GitHub", state)
                                else Line("Connect GitHub", state) { show("Connect GitHub") }
                            }
                        }
                        page == "machines" && machine != null -> MachineDetails(machine, show) {
                            page = "chats"
                        }
                        page == "machines" && phase == "empty" -> Unavailable(
                            "No Cloud Machines", "A Cloud machine runs your agents while your Mac sleeps.",
                            "New Cloud Machine") { show("New Cloud Machine") }
                        page == "machines" -> MachineList(show) { selected = it }
                        automation != null -> AutomationDetails(automation, show)
                        phase == "empty" -> Unavailable("No Automations",
                            "Ask your Chief (\"every weekday at 9, summarize my PRs\") to make one.")
                        else -> AutomationList(show) { selected = it }
                    }
                }
            }
        }
    }
    dialog?.let { action ->
        GalleryAction(action, machine, onDismiss = { dialog = null }, onShow = show)
    }
}

@Composable
private fun MachineList(show: (String) -> Unit, select: (Int) -> Unit) {
    Group {
        Line("Plan", "Pro")
        Line("Running", "2 of 3")
        Line("Saved", "3 of 10")
        Line("Machine hours", "41.5 of 200")
    }
    Group("Machines") {
        galleryMachines.forEachIndexed { i, machine ->
            val color = when (machine.status) {
                GalleryMachineStatus.RUNNING -> Color(0xff34c759)
                GalleryMachineStatus.STARTING -> MaterialTheme.colorScheme.primary
                GalleryMachineStatus.PAUSED -> Color(0xffff9500)
            }
            val actions = listOfNotNull(machine.powerAction)
            GalleryRow(machine.name, listOfNotNull(machine.status.label, machine.size, machine.cost).joinToString(" · "),
                color, actions, show, busy = machine.status == GalleryMachineStatus.STARTING) { select(i) }
        }
    }
    Group("Archives", "A deleted machine's disk, kept for a while. Restore makes a new machine from it.") {
        Snapshot("Archive of Old staging box", "3 GB · 4 days ago · kept for 26 more days", show)
    }
}

@Composable
private fun Snapshot(name: String, detail: String, show: (String) -> Unit) {
    GalleryRow(name, detail, null, listOf("Restore as New Machine", "Delete Snapshot"), show)
}

@Composable
private fun MachineDetails(machine: GalleryMachine, show: (String) -> Unit, chats: () -> Unit) {
    val paused = machine.status == GalleryMachineStatus.PAUSED
    val starting = machine.status == GalleryMachineStatus.STARTING
    Group(footer = if (paused) "Paused after it sat idle." else null) {
        Line("Status", machine.status.label)
        Line("Size", machine.size)
        machine.cost?.let { Line("Cost", it) }
        machine.lastActive?.let { Line("Last active", it) }
        if (paused) Line("Deleted automatically", "In 12 days")
    }
    Group {
        val power = machine.powerAction
        if (power == null) Line("Starting") else Action(power, show)
        Action("Rename Machine", show)
    }
    if (machine.status == GalleryMachineStatus.RUNNING) {
        Group(footer = "Open and start agent chats on it through your Mac.") { Line("Agent Chats", tap = chats) }
    }
    Group(footer = "Keep stops cmux from deleting it automatically. A machine can grow but not shrink.") {
        val idle = if (machine.idle == 0) "Off" else "${machine.idle} minutes"
        if (starting) Line("Pause When Idle", idle) else Line("Pause When Idle", idle) { show("Pause When Idle") }
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("Keep", Modifier.weight(1f))
            Switch(machine.keep, { show("Keep") }, enabled = !starting)
        }
        if (galleryMemory.any { it > machine.memory }) Action("Grow Memory", show, enabled = !starting)
    }
    Group("Snapshots") {
        machine.snapshot?.let { Snapshot(it, "6 GB · 2 days ago", show) }
        Action("Take Snapshot", show, enabled = !starting)
    }
    Group {
        if (paused) Action("Archive and Delete", show)
        Action("Delete Machine", show)
    }
}

@Composable
private fun AutomationList(show: (String) -> Unit, select: (Int) -> Unit) {
    galleryAutomations.forEachIndexed { i, entry ->
        Group(entry.section) {
            val detail = listOfNotNull(entry.schedule, if (entry.failed) "Last run failed" else null,
                if (!entry.enabled) "Paused" else null, entry.next?.let { "next $it" }).joinToString(" · ")
            val color = when {
                entry.failed -> MaterialTheme.colorScheme.error
                entry.history.isEmpty() -> MaterialTheme.colorScheme.onSurfaceVariant
                else -> Color(0xff34c759)
            }
            GalleryRow(entry.name, detail, color, entry.actions, show) { select(i) }
        }
    }
}

private val GalleryAutomation.actions get() =
    listOf("Run Now", if (enabled) "Pause" else "Resume", "Delete Automation")

@Composable
private fun AutomationDetails(row: GalleryAutomation, show: (String) -> Unit) {
    Group {
        Line("Schedule", row.schedule)
        Line("Status", if (row.enabled) "On" else "Paused")
        row.next?.let { Line("Next run", it) }
    }
    Group("Does") { SelectionContainer { Text(row.task, Modifier.padding(16.dp)) } }
    Group { row.actions.forEach { Action(it, show) } }
    Group("History") {
        if (row.history.isEmpty()) Line("No runs yet.")
        row.history.forEach { Line(it) }
    }
}

@Composable
private fun Group(
    title: String? = null,
    footer: String? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        title?.let {
            Text(it, Modifier.padding(horizontal = 14.dp), color = palette.onSurfaceVariant, fontSize = 14.sp)
        }
        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(palette.surface), content = content)
        footer?.let {
            Text(it, Modifier.padding(horizontal = 14.dp), color = palette.onSurfaceVariant, fontSize = 13.sp)
        }
    }
}

@Composable
private fun Line(title: String, detail: String? = null, tap: (() -> Unit)? = null) {
    val interaction = if (tap == null) Modifier else Modifier.clickable(onClick = tap)
    Row(Modifier.fillMaxWidth().then(interaction).padding(horizontal = 16.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(title, Modifier.weight(1f), fontSize = 16.sp)
        if (detail != null) Text(detail, Modifier.weight(1f), textAlign = TextAlign.End,
            color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 15.sp)
        if (tap != null) Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null,
            Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun Action(label: String, show: (String) -> Unit, enabled: Boolean = true) {
    val palette = MaterialTheme.colorScheme
    Text(label, Modifier.fillMaxWidth().clickable(enabled = enabled) { show(label) }.padding(16.dp),
        color = when {
            !enabled -> palette.onSurfaceVariant
            "Delete" in label -> palette.error
            else -> palette.primary
        })
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun GalleryRow(
    name: String, detail: String, color: Color?, actions: List<String>, show: (String) -> Unit,
    busy: Boolean = false, tap: (() -> Unit)? = null,
) {
    var expanded by remember { mutableStateOf(false) }
    val palette = MaterialTheme.colorScheme
    Box(Modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth().pointerInput(actions) {
                if (actions.isNotEmpty()) {
                    var distance = 0f
                    detectHorizontalDragGestures(
                        onDragStart = { distance = 0f },
                        onDragEnd = { if (distance < -36.dp.toPx()) expanded = true },
                        onHorizontalDrag = { _, delta -> distance += delta },
                    )
                }
            }.combinedClickable(
                onLongClick = if (actions.isEmpty()) null else ({ expanded = true }),
                onLongClickLabel = "More options",
                onClick = { if (tap != null) tap() else expanded = true },
            ).padding(horizontal = 16.dp, vertical = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (color != null) Box(Modifier.size(8.dp).clip(CircleShape).background(color))
            Column(Modifier.weight(1f)) {
                Text(name, fontSize = 17.sp)
                Text(detail, color = palette.onSurfaceVariant, fontSize = 13.sp)
            }
            if (busy) CmuxSpinner(Modifier.size(16.dp), strokeWidth = 2.dp)
            if (tap != null) Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null,
                Modifier.size(18.dp), tint = palette.onSurfaceVariant)
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            actions.forEach { label ->
                DropdownMenuItem(text = { Text(label) }, onClick = { expanded = false; show(label) })
            }
        }
    }
}

@Composable
private fun Unavailable(title: String, detail: String, label: String? = null, tap: (() -> Unit)? = null) {
    Column(Modifier.fillMaxWidth().padding(top = 72.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(Icons.Filled.Cloud, null, Modifier.size(44.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(title, fontSize = 20.sp, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
        Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        if (tap != null && label != null) Button(onClick = tap) { Text(label) }
    }
}

@Composable
private fun GalleryAction(action: String, machine: GalleryMachine?, onDismiss: () -> Unit, onShow: (String) -> Unit) {
    val creating = action == "New Cloud Machine"
    val renaming = action == "Rename Machine"
    val edit = creating || renaming || action == "Take Snapshot"
    val message = when (action) {
        "New Cloud Machine" -> "2 vCPU and a 16 GB disk. You pay while it runs. It pauses when idle."
        "Take Snapshot" -> "Saves the machine’s disk so you can restore it as a new machine."
        "Delete Machine" -> "Its disk and everything on it are gone for good."
        "Archive and Delete" -> "cmux keeps its disk as an archive you can restore for a while, then deletes the machine."
        "Delete Snapshot" -> "It can’t be restored after this."
        "Delete Automation" -> "It stops running. Its run history stays."
        else -> null
    }
    val choices = when (action) {
        "New Cloud Machine" -> galleryMemory.map { "$it GB" }
        "Grow Memory" -> galleryMemory.filter { it > (machine?.memory ?: 0) }.map { "$it GB" }
        "Pause When Idle" -> listOf("Off", "15 minutes", "30 minutes", "1 hour", "2 hours")
        else -> emptyList()
    }
    val preview = !edit && choices.isEmpty() && message == null
    var name by remember(action) { mutableStateOf(if (renaming) machine?.name.orEmpty() else "") }
    var choice by remember(action) {
        val initial = if (action == "Pause When Idle") {
            choices.getOrNull(listOf(0, 15, 30, 60, 120).indexOf(machine?.idle ?: 0))
        } else choices.firstOrNull()
        mutableStateOf(initial)
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(action) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (edit) OutlinedTextField(
                    value = name, onValueChange = { name = it.take(80) }, singleLine = true,
                    label = { Text(if (renaming) "Name" else "Name (optional)") },
                )
                if (creating) Text("Memory")
                choices.forEach { option ->
                    Row(Modifier.fillMaxWidth().clickable { choice = option },
                        verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(choice == option, onClick = { choice = option })
                        Text(option)
                    }
                }
                if (message != null) Text(message)
                Text("This preview is offline. Changes won’t be sent to cmux Cloud.")
            }
        },
        confirmButton = {
            TextButton(
                enabled = !renaming || name.isNotBlank(),
                onClick = { if (preview) onDismiss() else onShow("Preview only") },
            ) { Text(if (preview) "OK" else if (creating) "Create" else if (renaming) "Rename" else action) }
        },
        dismissButton = { if (!preview) TextButton(onClick = onDismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}

/** As in RecoveryGalleryRoot.cloudKept, the example relay never connects. */
@Composable
private fun ChiefCloudChats(start: String, onBack: () -> Unit, open: (String) -> Unit) {
    var phase by rememberSaveable(start) { mutableStateOf(start.removePrefix("chief-cloud-chats").trim('-')) }
    var seconds by rememberSaveable(start) { mutableIntStateOf(0) }
    var waiting by rememberSaveable(start) { mutableStateOf(false) }
    val machine = phase in setOf("connecting", "kept", "timeout", "no-chats")
    val back: () -> Unit = {
        when {
            waiting -> waiting = false
            machine -> phase = ""
            else -> onBack()
        }
    }
    BackHandler(onBack = back)
    val reconnect: () -> Unit = { seconds = 0; waiting = false; phase = "connecting" }
    LaunchedEffect(phase) {
        if (phase == "connecting" || phase == "kept") {
            while (seconds < 40) {
                kotlinx.coroutines.delay(1000)
                seconds++
            }
            waiting = false
            phase = "timeout"
        }
    }
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = back) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
        Text(if (machine) "atlas-dev" else "Cloud chats", Modifier.weight(1f),
            fontSize = 17.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        IconButton(onClick = { if (machine) reconnect() else phase = "" }) {
            Icon(Icons.Filled.Refresh, if (machine) "Reconnect" else "Refresh")
        }
        if (machine) IconButton(onClick = {}, enabled = false) { Icon(Icons.Filled.Add, "New Chat") }
    }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(18.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        when {
            waiting -> CmuxSpinner(role = "page")
            phase == "no-mac" -> Unavailable("Connect your Mac",
                "Cloud chats open through a Mac signed in to this account.", "Connect a Mac") { open("devices") }
            phase == "error" -> Unavailable("Couldn't load Cloud chats", "Try again.", "Retry") { phase = "" }
            phase == "empty" -> Unavailable("No Cloud machines", "Open a Cloud machine on your Mac.")
            phase == "loading" -> { CmuxSpinner(role = "page"); Text("Loading Cloud chats…") }
            phase == "no-chats" -> Unavailable("No chats", "Tap New Chat to start one on this Cloud machine.")
            phase == "connecting" -> {
                CmuxSpinner(role = "connecting")
                Text("Connecting to atlas-dev through Aziz’s Mac Studio…", textAlign = TextAlign.Center)
                Text(galleryWaitTime(seconds), color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            phase == "timeout" -> Unavailable("Couldn't connect",
                "No answer from atlas-dev through Aziz’s Mac Studio in 40 s.", "Retry", reconnect)
            phase == "kept" -> Group {
                galleryKeptChats.forEach { (title, prompt) ->
                    GalleryRow(title, prompt, null, emptyList(), {}) { waiting = true }
                }
            }
            else -> Group {
                Line("Mac", "Aziz’s Mac Studio")
                Line("atlas-dev", tap = reconnect)
            }
        }
    }
}
