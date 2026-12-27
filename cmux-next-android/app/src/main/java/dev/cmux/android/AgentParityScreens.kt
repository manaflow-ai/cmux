@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package dev.cmux.android

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

private fun parityErrorMessage(error: Throwable, fallback: String): String = when (error) {
    is AgentFeatureUnavailable -> error.message ?: fallback
    is AgentRefusal -> agentRefusalMessage(error.reason)
    else -> fallback
}

@Composable
internal fun AgentPermissionsSheet(controller: AgentParityController?, dismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    var reload by remember { mutableIntStateOf(0) }
    var permissions by remember { mutableStateOf<AgentChatPermissions?>(null) }
    var loading by remember { mutableStateOf(true) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var confirmRevoke by remember { mutableStateOf(false) }

    LaunchedEffect(controller, reload) {
        loading = true
        error = null
        permissions = null
        if (controller == null) {
            error = "Permissions are unavailable for this chat."
            loading = false
        } else {
            try {
                permissions = controller.chatPermissions()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                error = parityErrorMessage(failure, "Couldn’t load permissions. Try again.")
            } finally {
                loading = false
            }
        }
    }

    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp)) {
            Text("Permissions", style = MaterialTheme.typography.titleLarge)
            Spacer(Modifier.height(12.dp))
            when {
                loading -> {
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                    Text("Loading permissions…", Modifier.padding(top = 12.dp))
                }
                error != null -> {
                    Text(error!!, color = MaterialTheme.colorScheme.error)
                    Spacer(Modifier.height(12.dp))
                    OutlinedButton(onClick = { reload++ }) { Text("Try Again") }
                }
                permissions != null -> {
                    val current = permissions!!
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Allow for This Chat", Modifier.weight(1f))
                        Text(if (current.allowedForChat) "On" else "Off")
                    }
                    Text(
                        if (current.openGroups == 0) "No permission requests are waiting."
                        else "${current.openGroups} permission request${if (current.openGroups == 1) "" else "s"} waiting.",
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(top = 8.dp),
                    )
                    Spacer(Modifier.height(16.dp))
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        OutlinedButton(onClick = { reload++ }, enabled = !busy) {
                            Text("Refresh Permissions")
                        }
                        if (current.allowedForChat) {
                            Button(
                                onClick = { confirmRevoke = true },
                                enabled = !busy,
                            ) { Text("Revoke Chat Permission") }
                        }
                    }
                    if (busy) {
                        Spacer(Modifier.height(12.dp))
                        CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                    }
                }
            }
            Spacer(Modifier.height(18.dp))
            TextButton(onClick = dismiss, modifier = Modifier.align(Alignment.End)) { Text("Done") }
        }
    }

    if (confirmRevoke) {
        AlertDialog(
            onDismissRequest = { confirmRevoke = false },
            title = { Text("Revoke Allow for This Chat?") },
            text = { Text("The agent will ask again before each change in this chat.") },
            confirmButton = {
                TextButton(onClick = {
                    confirmRevoke = false
                    scope.launch {
                        busy = true
                        error = null
                        try {
                            controller?.revokeChatPermission()
                            reload++
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Exception) {
                            error = parityErrorMessage(failure, "Couldn’t revoke chat permission. Try again.")
                        } finally {
                            busy = false
                        }
                    }
                }) { Text("Revoke") }
            },
            dismissButton = { TextButton(onClick = { confirmRevoke = false }) { Text("Cancel") } },
        )
    }
}

@Composable
internal fun AgentHandoffSheet(controller: AgentParityController?, dismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    var reload by remember { mutableIntStateOf(0) }
    var targets by remember { mutableStateOf<List<AgentHandoffTarget>?>(null) }
    var loading by remember { mutableStateOf(true) }
    var preparing by remember { mutableStateOf<String?>(null) }
    var draft by remember { mutableStateOf<AgentHandoffDraft?>(null) }
    var capsule by remember { mutableStateOf("") }
    var checkpoint by remember { mutableStateOf("") }
    var attested by remember { mutableStateOf(false) }
    var starting by remember { mutableStateOf(false) }
    var receipt by remember { mutableStateOf<AgentHandoffReceipt?>(null) }
    var error by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(controller, reload) {
        if (draft != null || receipt != null) return@LaunchedEffect
        loading = true
        error = null
        targets = null
        if (controller == null) {
            error = "This session can’t continue in another agent."
            loading = false
        } else {
            try {
                targets = controller.handoffTargets()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                error = parityErrorMessage(failure, "Couldn’t load continuation targets. Try again.")
            } finally {
                loading = false
            }
        }
    }

    fun prepare(target: AgentHandoffTarget) {
        val session = controller ?: return
        if (preparing != null || target.unavailableReason != null) return
        preparing = target.id
        error = null
        scope.launch {
            try {
                val prepared = session.prepareHandoff(target)
                draft = prepared
                capsule = prepared.capsule
                checkpoint = prepared.checkpointReference.orEmpty()
                attested = false
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                error = parityErrorMessage(failure, "Couldn’t prepare the continuation. Try again.")
            } finally {
                preparing = null
            }
        }
    }

    fun discard() {
        if (starting) return
        val current = draft
        val session = controller
        if (current == null || session == null) {
            dismiss()
            return
        }
        scope.launch {
            session.discardHandoff(current)
            dismiss()
        }
    }

    val currentDraft = draft
    val bytes = agentHandoffByteCount(capsule)
    val canStart = agentHandoffCanStart(currentDraft, capsule, checkpoint, attested, starting)

    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { !starting })
    ModalBottomSheet(onDismissRequest = ::discard, sheetState = sheet) {
        Column(Modifier.fillMaxWidth().imePadding().padding(20.dp)) {
            Text(
                if (receipt == null) (currentDraft?.let { "Continue in ${it.target.name}" } ?: "Continue in…")
                else if (controller is AgentDemoSession) "Demo complete" else "Continuation started",
                style = MaterialTheme.typography.titleLarge,
            )
            Spacer(Modifier.height(12.dp))
            when {
                receipt != null -> {
                    Text(if (controller is AgentDemoSession) "Demo continuation reviewed. No Mac session was started."
                        else "Started a new ${receipt!!.targetName} session. This chat stays as it is.")
                    if (controller !is AgentDemoSession && receipt!!.targetSessionId.isNotBlank()) {
                        Text(
                            "Session ${receipt!!.targetSessionId}",
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            fontFamily = FontFamily.Monospace,
                            modifier = Modifier.padding(top = 8.dp),
                        )
                    }
                    Spacer(Modifier.height(12.dp))
                    Button(onClick = dismiss, modifier = Modifier.align(Alignment.End)) { Text("Done") }
                }
                currentDraft == null -> {
                    when {
                        loading -> {
                            LinearProgressIndicator(Modifier.fillMaxWidth())
                            Text("Loading available agents…", Modifier.padding(top = 12.dp))
                        }
                        error != null -> {
                            Text(error!!, color = MaterialTheme.colorScheme.error)
                            Spacer(Modifier.height(12.dp))
                            OutlinedButton(onClick = { reload++ }) { Text("Try Again") }
                        }
                        targets.orEmpty().isEmpty() -> {
                            Text("No other agent is available for this chat.")
                            Spacer(Modifier.height(12.dp))
                            OutlinedButton(onClick = { reload++ }) { Text("Refresh") }
                        }
                        else -> {
                            Text("Choose an agent to receive a reviewed continuation.", color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Spacer(Modifier.height(8.dp))
                            LazyColumn(Modifier.weight(1f, fill = false), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                items(targets.orEmpty(), key = { it.id }) { target ->
                                    val unavailable = target.unavailableReason
                                    TextButton(
                                        onClick = { prepare(target) },
                                        enabled = preparing == null && unavailable == null,
                                        modifier = Modifier.fillMaxWidth().testTag("handoff.target.${target.id}"),
                                    ) {
                                        Column(Modifier.fillMaxWidth()) {
                                            Text(target.name)
                                            Text(
                                                unavailable ?: target.family.orEmpty(),
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                style = MaterialTheme.typography.bodySmall,
                                            )
                                        }
                                    }
                                }
                            }
                            if (preparing != null) {
                                Spacer(Modifier.height(8.dp))
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                                    Text("Preparing continuation…", Modifier.padding(start = 10.dp))
                                }
                            }
                        }
                    }
                }
                else -> {
                    val target = currentDraft.target
                    Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                        Text("From this chat to ${target.name}", color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Spacer(Modifier.height(10.dp))
                        Text("Carried context", style = MaterialTheme.typography.titleMedium)
                        if (currentDraft.coverage.isEmpty()) {
                            Text("The Mac did not report coverage.", color = MaterialTheme.colorScheme.onSurfaceVariant)
                        } else {
                            currentDraft.coverage.forEach { item ->
                                Row(Modifier.fillMaxWidth().padding(vertical = 3.dp)) {
                                    Text(item.item.replace('_', ' ').replaceFirstChar { it.uppercase() }, Modifier.weight(1f))
                                    Text(item.status.name.lowercase().replaceFirstChar { it.uppercase() })
                                }
                            }
                        }
                        HorizontalDivider(Modifier.padding(vertical = 10.dp))
                        OutlinedTextField(
                            value = checkpoint,
                            onValueChange = { checkpoint = it },
                            modifier = Modifier.fillMaxWidth().testTag("handoff.checkpoint"),
                            label = { Text("Repository checkpoint") },
                            supportingText = { Text("Save a repository checkpoint before continuing.") },
                            singleLine = true,
                        )
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = attested, onCheckedChange = { attested = it }, modifier = Modifier.testTag("handoff.attest"))
                            Text("I saved the working changes, including the files I need to keep.")
                        }
                        OutlinedTextField(
                            value = capsule,
                            onValueChange = { capsule = it },
                            modifier = Modifier.fillMaxWidth().testTag("handoff.capsule"),
                            label = { Text("Context to carry forward") },
                            minLines = 4,
                            maxLines = 9,
                        )
                        Text(
                            "$bytes of ${currentDraft.maxBytes} bytes",
                            color = if (bytes > currentDraft.maxBytes) MaterialTheme.colorScheme.error
                            else MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.padding(top = 4.dp),
                        )
                    }
                    error?.let {
                        Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(top = 8.dp))
                    }
                    Spacer(Modifier.height(10.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        OutlinedButton(onClick = ::discard, enabled = !starting) { Text("Discard") }
                        Button(
                            onClick = {
                                val reviewed = currentDraft.copy(
                                    capsule = capsule,
                                    checkpointReference = checkpoint.trim(),
                                )
                                starting = true
                                error = null
                                scope.launch {
                                    try {
                                        val session = controller
                                        if (session == null) {
                                            error = "This session is no longer connected."
                                        } else {
                                            receipt = session.startHandoff(reviewed)
                                            draft = null
                                        }
                                    } catch (cancelled: CancellationException) {
                                        throw cancelled
                                    } catch (failure: Exception) {
                                        error = parityErrorMessage(failure, "Couldn’t start the continuation. Try again.")
                                    } finally {
                                        starting = false
                                    }
                                }
                            },
                            enabled = canStart, modifier = Modifier.weight(1f).testTag("handoff.start"),
                        ) { Text(if (starting) "Starting…" else "Continue in ${target.name}") }
                    }
                }
            }
            if (receipt == null && currentDraft == null) {
                Spacer(Modifier.height(12.dp))
                TextButton(onClick = dismiss, modifier = Modifier.align(Alignment.End)) { Text("Cancel") }
            }
        }
    }
}
