package dev.cmux.android

import android.content.Context
import android.view.View
import android.webkit.WebView
import androidx.annotation.UiThread
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import java.security.MessageDigest
import java.util.UUID
import java.util.WeakHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext

/** Mac IDs are opaque. Never use one as a filesystem name or alias it to the default profile. */
internal fun browserProfileName(macId: String): String? {
    if (macId.isBlank()) return null
    val digest = MessageDigest.getInstance("SHA-256").digest(macId.toByteArray(Charsets.UTF_8))
    return "cmux-mac-" + digest.joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
}

private val managedName = Regex("""(cmux-mac-[0-9a-f]{64})(?:-[0-9a-f]{32})?""")
private val liveProfiles = WeakHashMap<WebView, String>()
private val revokedProfiles = WeakHashMap<WebView, String>()
private fun Context.profileNames() = getSharedPreferences("cmux.browser.profiles", Context.MODE_PRIVATE)

@UiThread
internal fun browserProfileActive(web: WebView): Boolean = liveProfiles.containsKey(web)

/** Call immediately after destroy(). A busy profile may become deletable at this point. */
@UiThread
internal fun releaseBrowserProfile(web: WebView) {
    liveProfiles.remove(web)
    val retired = revokedProfiles.remove(web) ?: return
    withBrowserStore { store -> store.deleteProfile(retired) }
}

@UiThread
private fun withBrowserStore(action: (ProfileStore) -> Boolean): Boolean = try {
    WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE) && action(ProfileStore.getInstance())
} catch (_: RuntimeException) {
    false
}

/** Persist only the active generation. A missing mapping always creates a clean profile,
 * even if a retired generation or the original deterministic profile still exists. */
internal fun selectBrowserProfile(base: String, previous: String?): String {
    if (previous != null && previous != base && profileOwner(previous) == base) return previous
    return "$base-" + UUID.randomUUID().toString().replace("-", "")
}

/** Call before configuring the WebView or loading content. Only the offline demo may use the default. */
@UiThread
internal fun assignBrowserProfile(view: WebView, macId: String, demo: Boolean): Boolean {
    if (demo) return true
    val base = browserProfileName(macId) ?: return false
    return withBrowserStore { store ->
        val names = view.context.profileNames()
        val previous = names.getString(base, null)
        val name = selectBrowserProfile(base, previous)
        if (name != previous) names.edit().putString(base, name).apply()
        // If deletion was refused while a tab was open, retry when this Mac next opens.
        val retired = store.allProfileNames.filter { it != name && profileOwner(it) == base }
        deleteNames(retired, store::deleteProfile)
        WebViewCompat.setProfile(view, name)
        if (WebViewCompat.getProfile(view).name != name) return@withBrowserStore false
        liveProfiles[view] = name
        true
    }
}

internal suspend fun clearBrowserSignIns(context: Context, macIds: List<String>): Boolean =
    revokeProfiles(context, macIds, forgetChoices = false)

internal suspend fun forgetBrowserSignIns(context: Context, macId: String): Boolean =
    revokeProfiles(context, listOf(macId), forgetChoices = true)

internal suspend fun clearAllBrowserSignIns(context: Context): Boolean =
    revokeProfiles(context, null, forgetChoices = true)

/** Retire the storage name before asking WebView to delete it. WebView may refuse deletion
 * while the profile is loaded. No future tab is allowed to reopen that profile. */
private suspend fun revokeProfiles(
    context: Context,
    macIds: List<String>?,
    forgetChoices: Boolean,
): Boolean = withContext(NonCancellable + Dispatchers.Main.immediate) {
    val owners = macIds?.map { browserProfileName(it) ?: return@withContext false }?.toSet()
    if (macIds == null) forgetAllBrowserHistory() else forgetBrowserHistory(macIds)
    val retire = context.profileNames().edit()
    if (owners == null) retire.clear() else owners.forEach { retire.remove(it) }
    val choices = if (forgetChoices) {
        val prefs = context.getSharedPreferences("cmux", Context.MODE_PRIVATE)
        prefs.edit().apply {
            if (macIds != null) macIds.forEach { remove("browserSignIns.$it") }
            else prefs.all.keys.filter { it.startsWith("browserSignIns.") }.forEach { remove(it) }
        }
    } else null
    liveProfiles.toMap().forEach { (web, name) ->
        if (owners == null || profileOwner(name) in owners) {
            liveProfiles.remove(web)
            revokedProfiles[web] = name
            try {
                web.visibility = View.INVISIBLE
                web.settings.blockNetworkLoads = true
                web.settings.javaScriptEnabled = false
                web.stopLoading()
                web.onPause()
            } catch (_: RuntimeException) {
                // The renderer may already have been released.
            }
        }
    }
    // Apply immediately on the main thread, then flush off-thread before returning.
    retire.apply()
    choices?.apply()
    val removed = withBrowserStore { store ->
        val existing = store.allProfileNames.toSet()
        if (macIds == null) deleteNames(existing.filter { profileOwner(it) != null }, store::deleteProfile)
        else deleteBrowserProfiles(macIds, existing, store::deleteProfile)
    }
    val persisted = withContext(Dispatchers.IO) { context.profileNames().edit().commit() }
    persisted && removed
}

internal fun profileOwner(name: String): String? = managedName.matchEntire(name)?.groupValues?.get(1)

internal fun deleteBrowserProfiles(
    macIds: List<String>,
    existing: Set<String>,
    delete: (String) -> Boolean,
): Boolean {
    val owners = macIds.map { browserProfileName(it) ?: return false }.toSet()
    return deleteNames(existing.filter { profileOwner(it) in owners }, delete)
}

private fun deleteNames(names: List<String>, delete: (String) -> Boolean): Boolean {
    var success = true
    for (name in names) {
        try {
            if (!delete(name)) success = false
        } catch (_: RuntimeException) {
            // Continue clearing the other selected Macs even if one profile is still busy.
            success = false
        }
    }
    return success
}
