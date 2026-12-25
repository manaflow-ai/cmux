package dev.cmux.android

import android.widget.Toast
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/** Every authenticated Android shell has a live coordinator. Review and mock
 * teams have no authenticated mobile service and must never issue invitations. */
@Composable
internal fun TeamInvitationDialog(teamId: String, name: String, dismiss: () -> Unit) {
    val context = LocalContext.current
    if (LocalDemo.current) {
        LaunchedEffect(teamId) {
            Toast.makeText(context, R.string.team_invite_unavailable, Toast.LENGTH_SHORT).show()
            dismiss()
        }
        return
    }
    val identity = LocalIdentity.current
    key(identity, teamId) {
        TeamInvitationEmail(name, dismiss) { address ->
            identity.teamInvitations().send(teamId, address)
        }
    }
}

@Composable
internal fun TeamInvitationEmail(name: String, dismiss: () -> Unit, send: suspend (String) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var address by remember { mutableStateOf("") }
    var sending by remember { mutableStateOf(false) }
    var error by remember { mutableIntStateOf(0) }
    fun submit() {
        if (sending) return
        val email = address.trim()
        if (!IdentityProtocol.validEmail(email)) {
            error = R.string.team_invite_invalid_email
            return
        }
        sending = true
        error = 0
        scope.launch {
            try {
                send(email)
                ensureActive()
                Toast.makeText(context, R.string.team_invite_sent, Toast.LENGTH_SHORT).show()
                dismiss()
            } catch (_: IdentityError) {
                error = R.string.team_invite_failed
            } finally {
                sending = false
            }
        }
    }
    AlertDialog(
        onDismissRequest = { if (!sending) dismiss() },
        title = { Text(stringResource(R.string.team_invite_to, name)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(stringResource(R.string.team_invite_message))
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(
                    value = address,
                    onValueChange = { address = it; error = 0 },
                    modifier = Modifier.testTag("team.invitation.email"),
                    singleLine = true,
                    enabled = !sending,
                    label = { Text(stringResource(R.string.team_invite_email)) },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email),
                    isError = error == R.string.team_invite_invalid_email,
                )
                if (error != 0) {
                    Text(stringResource(error), Modifier.testTag("team.invitation.error"), color = MaterialTheme.colorScheme.error)
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = !sending && address.isNotBlank(),
                modifier = Modifier.testTag("team.invitation.send"),
                onClick = ::submit,
            ) {
                if (sending) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                else Text(stringResource(R.string.ios_voice_chieflive_button_send))
            }
        },
        dismissButton = {
            TextButton(enabled = !sending, onClick = dismiss) {
                Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel))
            }
        },
    )
}
