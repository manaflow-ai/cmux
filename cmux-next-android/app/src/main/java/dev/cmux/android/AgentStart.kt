package dev.cmux.android

import java.io.IOException
import org.json.JSONObject

/** The daemon's identify capability for starting an unbound app-tab chat from a phone send. */
internal const val AGENT_SESSION_START_APP_TAB = "agent-session-start-app-tab-v1"
/** The daemon lane's baseline support for starting an agent session. */
internal const val AGENT_SESSION_START = "agent-session-start-v1"

internal enum class AgentStartSupport { UNKNOWN, SUPPORTED, OUTDATED }

/**
 * Capabilities come from the daemon's `identify` reply. The Mac host's version list is not a
 * capability source because it describes host services, not the daemon behind this connection.
 */
internal fun daemonCapabilities(identify: JSONObject): Set<String> {
    val values = identify.optJSONArray("capabilities") ?: return emptySet()
    return buildSet {
        for (index in 0 until values.length()) {
            val capability = values.opt(index) as? String ?: continue
            if (capability.isNotBlank() && capability.length <= 160 && capability.none { it.isISOControl() }) {
                add(capability)
            }
        }
    }
}

internal fun appTabStartSupport(capabilities: Set<String>?): AgentStartSupport = when {
    capabilities == null -> AgentStartSupport.UNKNOWN
    AGENT_SESSION_START_APP_TAB in capabilities -> AgentStartSupport.SUPPORTED
    AGENT_SESSION_START in capabilities -> AgentStartSupport.OUTDATED
    else -> AgentStartSupport.UNKNOWN
}

internal fun supportsAppTabStart(capabilities: Set<String>?) =
    appTabStartSupport(capabilities) == AgentStartSupport.SUPPORTED

/** A daemon without the baseline capability is not known to be an old cmux. */
internal fun mayStartAppTab(capabilities: Set<String>?) =
    appTabStartSupport(capabilities) != AgentStartSupport.OUTDATED

/** Parameters for daemon `agent-session-start`. Empty harness means the Mac's default agent. */
internal fun appTabStartParams(
    surface: Int,
    harness: String? = null,
    model: String? = null,
    cwd: String? = null,
    homeConfirmed: Boolean = false,
): JSONObject {
    require(surface >= 0)
    val result = JSONObject().put("surface", surface)
    harness?.trim()?.takeIf { it.isNotEmpty() }?.let { require(it.length <= 160); result.put("harness", it) }
    model?.trim()?.takeIf { it.isNotEmpty() }?.let { require(it.length <= 240); result.put("model", it) }
    cwd?.trim()?.takeIf { it.isNotEmpty() }?.let {
        require(it.startsWith('/') && '\u0000' !in it)
        result.put("cwd", it)
    }
    if (homeConfirmed) result.put("home_confirmed", true)
    return result
}

internal sealed class AppTabStartResult {
    data class Bound(val sessionId: String) : AppTabStartResult()
    data class Untrusted(val cwd: String?) : AppTabStartResult()
    data class HomeUnconfirmed(val cwd: String?) : AppTabStartResult()
    data class Refused(val reason: String?) : AppTabStartResult()
    data object Unsupported : AppTabStartResult()
    data object Offline : AppTabStartResult()
}

private val unsupportedReasons = setOf(
    "daemon.outdated", "daemon.updating", "acpmux.outdated", "agent_session.outdated",
)

/** Convert one daemon reply without exposing its raw JSON or error URL to a person. */
internal fun appTabStartResult(reply: JSONObject, fallbackCwd: String? = null): AppTabStartResult {
    if (reply.optBoolean("ok")) {
        val data = reply.optJSONObject("data")
        val session = data?.text("session")?.takeIf { it.isNotBlank() }
        return if (session != null) AppTabStartResult.Bound(session)
        else throw IOException("The Mac didn't start the chat.")
    }
    val data = reply.optJSONObject("data")
    val reason = data?.text("reason") ?: reply.optString("reason").takeIf { it.isNotBlank() }
    // A host refusal is distinct from a folder decision. Only folder-specific
    // codes may lead to a trust prompt on a modern Mac.
    val code = reply.text("error_code")
    val folder = data?.text("cwd") ?: fallbackCwd
    if (reason.orEmpty() in unsupportedReasons) return AppTabStartResult.Unsupported
    if (reason.orEmpty() in setOf("device.revoked", "device.pending", "chief.separate_agent_service",
            "chief.owner_outdated", "chief.access_unconfirmed", "remote.cwd_outside_roots")) {
        return AppTabStartResult.Refused(reason)
    }
    when (code) {
        "agent_session.bound" -> return data?.text("session")?.takeIf { it.isNotBlank() }
            ?.let { AppTabStartResult.Bound(it) } ?: AppTabStartResult.Refused(code)
        "agent_session.home_unconfirmed" -> return AppTabStartResult.HomeUnconfirmed(folder)
        "agent_session.untrusted_folder" -> return AppTabStartResult.Untrusted(folder)
        "agent_session.above_home", "agent_session.not_trusted", "not_trusted" ->
            return AppTabStartResult.Refused(reason ?: code)
        "forbidden", "unknown_command", "unknown_cmd" -> return AppTabStartResult.Unsupported
    }
    return when (reason.orEmpty()) {
        "agent_session.not_trusted", "not_trusted", "trust.untrusted", "trust.pending" ->
            AppTabStartResult.Untrusted(data?.text("cwd") ?: fallbackCwd)
        "trust.home_unconfirmed", "home_unconfirmed" ->
            AppTabStartResult.HomeUnconfirmed(data?.text("cwd") ?: fallbackCwd)
        "offline", "link.closed", "connection.closed" -> AppTabStartResult.Offline
        else -> AppTabStartResult.Refused(reason)
    }
}

/** Picks made in the composer win over the tab's stored pick. Empty means use the Mac default. */
internal fun mergedAppTabConfig(picks: AgentConfig, tabHarness: String?): AgentConfig {
    if (picks.harness.isNotBlank()) return picks
    return picks.copy(harness = tabHarness.orEmpty())
}

internal data class AppTabFirstMessage(
    val promptId: String,
    val text: String,
    val attachments: List<String> = emptyList(),
) {
    init {
        require(promptId.isNotBlank())
        require(text.isNotBlank() || attachments.isNotEmpty())
        require(attachments.all { it.startsWith('/') && '\u0000' !in it })
    }

    val turnId: String get() = "start-$promptId"
}

internal data class AgentFolderTrust(val path: String, val home: Boolean)

internal fun agentFolderTrust(result: AppTabStartResult): AgentFolderTrust? {
    val path = when (result) {
        is AppTabStartResult.HomeUnconfirmed -> result.cwd
        is AppTabStartResult.Untrusted -> result.cwd
        else -> null
    } ?: return null
    if (!path.startsWith('/') || path.startsWith("//") || path == "/" || path.trim() != path ||
        path.split('/').any { it == ".." || it == "." } ||
        path.any { it.isISOControl() || it.category == CharCategory.FORMAT }) return null
    return AgentFolderTrust(path, result is AppTabStartResult.HomeUnconfirmed)
}
