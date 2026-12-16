package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.net.URL
import javax.net.ssl.HttpsURLConnection

internal const val defaultCallModel = "gpt-realtime-2.1"
internal const val defaultCallVoice = "marin"

private val voiceModels = mapOf(
    defaultCallModel to "GPT Realtime 2.1", "gpt-realtime-2.1-mini" to "GPT Realtime 2.1 mini",
)
private val voices = listOf("marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse")
    .associateWith { it.replaceFirstChar { c -> c.uppercase() } }

private fun callRecord(session: JSONObject) = "chief.call." + session.getString("id")

internal suspend fun IdentityService.chiefCallKey(): String? = identityIO {
    val expected = session()
    if (expected.optBoolean("demo")) return@identityIO null
    val key = vault.get(callRecord(expected))?.text("key")
    if (session().text("sessionId") != expected.text("sessionId")) throw IdentityError("Sign in again.")
    key
}

private suspend fun IdentityService.updateCallKey(candidate: String?, model: String) = identityIO {
    val expected = session()
    if (expected.optBoolean("demo")) throw IdentityError("API keys aren’t available in the demo.")
    val stored = candidate?.trim()?.let { key ->
        if (model !in voiceModels || !key.startsWith("sk-") || key.length !in 20..1024 || key.any { it.code !in 33..126 }) {
            throw IdentityError("Enter a valid OpenAI API key.")
        }
        // Authenticate only to the model endpoint. Never follow a redirect with an Authorization header.
        val connection = URL("https://api.openai.com/v1/models/$model").openConnection() as HttpsURLConnection
        val code = try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 10_000
            connection.readTimeout = 10_000
            connection.useCaches = false
            connection.setRequestProperty("Authorization", "Bearer $key")
            connection.responseCode
        } finally {
            connection.disconnect()
        }
        when (code) {
            200 -> JSONObject().put("key", key)
            401 -> throw IdentityError("OpenAI refused this key.")
            403, 404 -> throw IdentityError("The selected model isn’t available to this project.")
            429 -> throw IdentityError("This project has reached its usage limit.")
            else -> throw IdentityError("Couldn’t verify your key. Try again.")
        }
    }
    // Sign-out and account deletion take this same lock. Never save across an account change.
    updateSession(expected) { vault.put(callRecord(expected), stored) }
}

private suspend fun IdentityService.callIsConfigured(): Boolean = chiefCallKey() != null

@Composable
internal fun settingsCallSummary(): String {
    val prefs = settingsPrefs()
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    var configured by remember(identity, demo) { mutableStateOf(false) }
    LaunchedEffect(identity, demo) {
        if (!demo) {
            configured = try { identity.callIsConfigured() } catch (_: IdentityError) { false }
        }
    }
    val model = prefs.getString("callModel", defaultCallModel)
    return if (configured) voiceModels[model].orEmpty() else "Not set up"
}

@Composable
internal fun SettingsCalls(open: (String) -> Unit) {
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val scope = rememberCoroutineScope()
    var configured by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val model = prefs.getString("callModel", defaultCallModel) ?: defaultCallModel
    LaunchedEffect(identity, demo) {
        if (!demo) {
            try { configured = identity.callIsConfigured() }
            catch (e: IdentityError) { error = e.message }
        }
    }
    fun save(candidate: String?) {
        if (demo || busy) return
        busy = true
        error = null
        scope.launch {
            try {
                identity.updateCallKey(candidate, model)
                configured = candidate != null
                editing = false
            } catch (e: IdentityError) {
                error = e.message
            } finally {
                busy = false
            }
        }
    }
    SettingsGroup(
        "OpenAI API key",
        if (demo) "The demo doesn’t use or save a key."
        else "Calls go directly to OpenAI, which bills your account. The key is encrypted for this cmux account on this device.",
    ) {
        if (!demo) {
            if (configured) SettingsItem("API key", "••••••••")
            SettingsItem(if (configured) "Replace Key" else "Add Key") { if (!busy) { editing = true; error = null } }
            if (configured) SettingsItem("Remove Key", destructive = true) { if (!busy) removing = true }
            if (!editing) error?.let { SettingsNote(it) }
        }
        if (configured || demo) SettingsItem("Call Chief") { open("chief-call") }
    }
    SettingsGroup("Voice", "Changes apply to the next call.") {
        SettingsChoice("Model", "callModel", voiceModels, defaultCallModel)
        SettingsChoice("Voice", "callVoice", voices, defaultCallVoice)
    }
    SettingsGroup {
        SettingsWebLink("Get an API key", "https://platform.openai.com/api-keys")
        SettingsWebLink("Usage and billing", "https://platform.openai.com/usage")
    }
    if (editing) {
        var draft by remember { mutableStateOf("") }
        AlertDialog(
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            onDismissRequest = { if (!busy) editing = false },
            title = { Text("OpenAI API key") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    OutlinedTextField(
                        draft, { draft = it }, Modifier.fillMaxWidth(), singleLine = true, enabled = !busy,
                        placeholder = { Text("Paste your key") },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        visualTransformation = PasswordVisualTransformation(),
                    )
                    Text("Saving checks this key with OpenAI for the selected model.")
                    if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                }
            },
            confirmButton = {
                TextButton(onClick = { save(draft); draft = "" }, enabled = !busy && draft.isNotBlank()) { Text("Save Key") }
            },
            dismissButton = { TextButton(onClick = { editing = false }, enabled = !busy) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
    if (removing) AlertDialog(
        onDismissRequest = { removing = false }, title = { Text("Remove your OpenAI API key?") },
        text = { Text("Calls will be unavailable until you add a key again.") },
        confirmButton = { TextButton(onClick = { removing = false; save(null) }) {
            Text("Remove Key", color = MaterialTheme.colorScheme.error)
        } },
        dismissButton = { TextButton(onClick = { removing = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}
