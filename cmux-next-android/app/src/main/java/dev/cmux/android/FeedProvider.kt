package dev.cmux.android

import androidx.compose.runtime.*

internal class FeedContext(val model: FeedModel, val marks: FeedMarks, val menu: FeedMenuActions) {
    var demoCount by mutableStateOf<Int?>(null)
}

internal val LocalFeed = compositionLocalOf<FeedContext?> { null }

/** Keep the badge and pending requests current while the user is on a different tab.
 * Terminal notices have their own source, independent of the optional Feed tab. */
@Composable
internal fun FeedProvider(enabled: Boolean, teamKey: String?, content: @Composable () -> Unit) {
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val scope = "feed." + (teamKey ?: "default")
    val state = if (enabled) {
        val marks = remember(prefs, scope) { FeedMarks(prefs, scope) }
        if (!demo && teamKey != null) {
            val requests = LocalLive.current.macRequests
            DisposableEffect(requests, teamKey) {
                requests.enabledTeam.value = teamKey
                onDispose { requests.enabledTeam.compareAndSet(teamKey, null) }
            }
            MacFeedNoticeEffect(requests, teamKey, marks.done)
        }
        val model = rememberFeedModel("feed", scope)
        if (!demo && !model.connecting && model.error == null) FeedNoticeEffect(model.posts, marks)
        LaunchedEffect(model.posts, marks) {
            val acknowledged = model.posts.filter { it.acknowledged }.map { it.id }.toSet()
            if (acknowledged.isNotEmpty()) marks.importRead(acknowledged)
        }
        if (!demo) {
            val states by LocalLive.current.status.collectAsState()
            val target = model.mac
            val connection = target?.let { states[it] }
            val individualReads = marks.individualReads
            LaunchedEffect(model, model.posts, individualReads, connection) {
                if (connection == LiveStatus.CONNECTED) model.syncRead(individualReads)
            }
        }
        key(model, marks) {
            // The reads survive tab switches but end with the team or account.
            val jobs = rememberCoroutineScope()
            val live = LocalLive.current
            remember { FeedContext(model, marks, FeedMenuActions(jobs, live)) }
        }
    } else null
    CompositionLocalProvider(LocalFeed provides state, content = content)
}

internal fun List<FeedPost>.waitingCount(marks: FeedMarks) = count {
    // The badge counts open requests. Muting filters rows without resolving them.
    it.needsYou && it.id !in marks.done
}
