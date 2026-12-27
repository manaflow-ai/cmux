package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import org.json.JSONObject

/** Opaque, ephemeral material. Neither class is saveable or printable. */
internal class AgentPassword(value: String) {
    private var pending: String? = value.takeUnless { it.isEmpty() }

    fun take(): String = requireNotNull(pending).also { pending = null }
    fun clear() { pending = null }
    override fun toString() = "(private)"
}

internal class AgentElevation private constructor(
    val id: String,
    val command: String,
    val host: String,
    val reason: String,
    val seconds: Int?,
    val instance: String,
    val nonce: String,
) {
    override fun toString() = "(private request)"

    companion object {
        const val capability = "elevation-cards-v1"
        private val plain = Regex("[A-Za-z0-9_@%+=:,./-]+")
        private fun quote(arg: String) =
            if (arg.matches(plain)) arg else "'" + arg.replace("'", "'\\''") + "'"

        fun from(msg: JSONObject): AgentElevation? {
            val argv = msg.optJSONArray("argv") ?: return null
            val args = (0 until argv.length()).map { argv.opt(it) as? String ?: return null }
            if (args.isEmpty() || args.first().isBlank()) return null
            // Invisible control characters can obscure the command a person is authorizing.
            if (args.any { arg -> arg.any { it.isISOControl() || it.category == CharCategory.FORMAT } }) return null
            return AgentElevation(
                msg.text("secretId") ?: return null, "sudo " + args.joinToString(" ", transform = ::quote),
                msg.text("host") ?: return null, msg.text("reason").orEmpty(),
                msg.optInt("timeoutSecs").takeIf { it > 0 },
                msg.text("personInstance") ?: return null, msg.text("decisionNonce") ?: return null,
            )
        }
    }
}

@Composable
internal fun AgentElevationCard(
    ask: AgentElevation,
    agent: String,
    sending: Boolean,
    answer: (AgentPassword?) -> Unit,
) {
    var confirm by remember(ask) { mutableStateOf(false) }
    Column(
        Modifier.fillMaxWidth().heightIn(max = 356.dp).verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text("${agent.ifBlank { "The agent" }} asks to run this as root on ${ask.host}",
            style = MaterialTheme.typography.titleMedium)
        if (ask.reason.isNotBlank()) Text(ask.reason)
        Text(ask.command, fontFamily = FontFamily.Monospace)
        ask.seconds?.let { Text("Stops after $it seconds") }
        Text("Your password goes to sudo on the Mac for this command only.")
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            OutlinedButton(onClick = { answer(null) }, enabled = !sending, modifier = Modifier.weight(1f)) {
                Text("Deny")
            }
            Button(onClick = { confirm = true }, enabled = !sending, modifier = Modifier.weight(1f)) {
                Text("Approve…")
            }
        }
        if (sending) LinearProgressIndicator(Modifier.fillMaxWidth())
    }
    if (!confirm) return
    var field by remember(ask) { mutableStateOf("") }
    fun dismiss() {
        field = ""
        confirm = false
    }
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    DisposableEffect(lifecycle, ask) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) dismiss() }
        lifecycle?.addObserver(observer)
        onDispose {
            lifecycle?.removeObserver(observer)
            field = ""
        }
    }
    AlertDialog(
        onDismissRequest = ::dismiss,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text("Run as root on ${ask.host}?") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(ask.command, fontFamily = FontFamily.Monospace)
                OutlinedTextField(
                    value = field, onValueChange = { field = it }, singleLine = true,
                    label = { Text("Mac password") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    visualTransformation = PasswordVisualTransformation(),
                )
            }
        },
        dismissButton = { TextButton(onClick = ::dismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        confirmButton = {
            TextButton(
                enabled = field.isNotEmpty() && !sending,
                onClick = {
                    val password = AgentPassword(field)
                    dismiss()
                    answer(password)
                },
            ) { Text("Approve") }
        },
    )
}
