package dev.cmux.android

import android.content.SharedPreferences
import android.webkit.WebView
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull

/** The prompt and its continuation belong to the same tab and load.
 * Navigating elsewhere cancels that load without remembering an answer. */
internal class BrowserConsentRequest {
    private var pending by mutableStateOf<CompletableDeferred<BrowserConsent>?>(null)
    val waiting get() = pending != null
    fun answer(answer: BrowserConsent) { pending?.complete(answer) }

    private suspend fun ask(): BrowserConsent {
        val choice = CompletableDeferred<BrowserConsent>()
        pending = choice
        return try {
            choice.await()
        } finally {
            if (pending === choice) pending = null
        }
    }

    /** Returns true when Don't Allow retired this WebView and a clean one is needed. */
    suspend fun prepare(
        live: LiveSession, target: BrowserPageSource, prefs: SharedPreferences, view: WebView, state: BrowserState,
        current: () -> Boolean,
    ): Boolean {
        val key = "browserSignIns.${target.mac}"
        fun choice() = prefs.getString(key, "ask")
        fun active() = current() && target.connected(live) && browserProfileActive(view) && choice() != "deny"
        if (!active()) return false
        val offer = target.offer(live, choice())
        if (!active()) return false
        val answer = when (offer) {
            BrowserOffer.Ask -> ask()
            BrowserOffer.Allowed -> BrowserConsent.Always
            BrowserOffer.Disabled -> {
                state.notice = "Sharing cookies and site data is off on this Mac."
                return false
            }
            BrowserOffer.Unsupported -> return false
        }
        if (!active()) return false
        when (answer) {
            BrowserConsent.Cancel -> return false
            BrowserConsent.Never -> {
                prefs.edit().putString(key, "deny").apply()
                clearBrowserSignIns(view.context, listOf(target.mac))
                return true
            }
            BrowserConsent.Always -> {
                if (offer == BrowserOffer.Allowed && choice() != "allow") return false
                prefs.edit().putString(key, "allow").apply()
            }
            BrowserConsent.Once -> Unit
        }
        try {
            val receipt = target.receive(live, answer)
            if (receipt != null && active()) {
                withTimeoutOrNull(8_000) { receipt.applyTo(view, state, ::active) }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A refused or unsupported hand-off still opens the page on this phone.
            state.endSiteImport()
        }
        return false
    }
}

@Composable
internal fun BrowserSignInDialog(macName: String, site: String, answer: (BrowserConsent) -> Unit) {
    AlertDialog(
        onDismissRequest = { answer(BrowserConsent.Cancel) },
        title = { Text("Use your sign-in from $macName?") },
        text = {
            Text("Allow this Mac to share cookies and site data for $site with Android. Always Allow applies to future pages from this Mac. Don’t Allow removes this Mac’s local site data.")
        },
        confirmButton = {
            Column {
                TextButton({ answer(BrowserConsent.Once) }) { Text("Allow") }
                TextButton({ answer(BrowserConsent.Always) }) { Text("Always Allow") }
            }
        },
        dismissButton = {
            Column {
                TextButton({ answer(BrowserConsent.Never) }) { Text("Don’t Allow") }
                TextButton({ answer(BrowserConsent.Cancel) }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
            }
        },
    )
}
