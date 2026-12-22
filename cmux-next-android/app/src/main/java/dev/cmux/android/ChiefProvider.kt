package dev.cmux.android

import androidx.compose.runtime.*

/** One primary conversation across tabs. The same Rust sender owns a draft
 * from Send through its eventual acknowledgement, even when the conversation
 * is hidden. A different account, team or Mac gets a separate scope. */
internal class ChiefInbox(val session: ChiefSession) {
    var retry by mutableIntStateOf(0)
    fun reconnect() { retry++ }
}

internal val LocalChiefInbox = staticCompositionLocalOf<ChiefInbox?> { null }

@Composable
internal fun ChiefProvider(content: @Composable () -> Unit) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val prefs = LocalPrefs.current
    val team by live.teamId.collectAsState()
    val mac by live.macId.collectAsState()
    val kept = key(identity, live, demo, team, mac) {
        val scope = rememberCoroutineScope()
        val inbox = remember {
            if (demo || mac == null) null
            else ChiefInbox(ChiefSession(false, "chief", mac, null, live, identity, prefs, scope))
        }
        if (inbox != null) LaunchedEffect(inbox, inbox.retry) { inbox.session.listen() }
        inbox
    }
    CompositionLocalProvider(LocalChiefInbox provides kept, content = content)
}
