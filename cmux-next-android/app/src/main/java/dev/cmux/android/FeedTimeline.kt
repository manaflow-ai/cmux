package dev.cmux.android

/** The view's projection of one agent turn. Keep its source Mac and tab when opening or replying. */
internal data class FeedPost(
    val id: String,
    val mac: String,
    val workspace: String,
    val tabId: String,
    val name: String,
    val row: AgentRow,
    val createdAt: Long,
    val quote: String? = null,
    val terminal: Boolean = false,
    val needsInput: Boolean = false,
    val fromAgent: Boolean = false,
    val route: String = if (terminal) "terminal" else "agent",
    val workspaceId: String = workspace,
    val sourceMac: String = mac,
    val agentSession: String? = null,
    val acknowledged: Boolean = false,
    val turn: String? = null,
    val lastSeq: Long = 0,
    val tabTitle: String? = null,
    val offersAlways: Boolean = false,
    /** True only for a daemon `notify --reply` row. Agent hook rows use the
     * Feed composer path and must not gain a lock-screen Reply action. */
    val replyable: Boolean = false,
    val macRequest: MacFeedRequest? = null,
) {
    val place: String get() {
        val title = tabTitle?.trim().orEmpty()
        return when {
            title.isEmpty() || title.equals(name, true) || title.equals(workspace, true) -> workspace
            workspace.isEmpty() -> title
            else -> "$workspace › $title"
        }
    }
    val needsYou: Boolean get() = row.resolved == null &&
        (needsInput || row.kind == AgentRowKind.QUESTION || row.kind == AgentRowKind.PERMISSION)
    val takesReply: Boolean get() = macRequest == null && (!terminal || !needsInput && row.kind == AgentRowKind.RESPONSE)
    val hasDestination: Boolean get() = macRequest == null || macRequest.url != null
    val label: String? get() = when {
        row.kind == AgentRowKind.FAILED -> "Failed"
        !needsYou -> null
        needsInput -> "Needs input"
        row.kind == AgentRowKind.QUESTION -> "Question"
        else -> "Needs permission"
    }

    private val canAllow: Boolean get() = terminal || row.permissionId == null || row.allowOptionId != null
    private val canReject: Boolean get() = terminal || row.permissionId == null || row.rejectOptionId != null

    fun acceptsDecision(action: FeedAction): Boolean = needsYou && !needsInput && when (row.kind) {
        AgentRowKind.PERMISSION -> when (action) {
            FeedAction.DENY -> canReject
            FeedAction.ALLOW -> canAllow
            FeedAction.ALWAYS_ALLOW -> if (terminal) offersAlways else "allow_always" in row.permissionOptions
            FeedAction.ALWAYS_DENY -> !terminal && "reject_always" in row.permissionOptions
            else -> false
        }
        AgentRowKind.QUESTION -> action == FeedAction.DECLINE && canReject
        else -> false
    }

    fun permissionActions(): List<FeedAction> {
        if (terminal || row.permissionOptions.isEmpty()) {
            return listOf(FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW, FeedAction.DENY).filter(::acceptsDecision)
        }
        return row.permissionOptions.keys.mapNotNull { kind ->
            when (kind) {
                "allow_once" -> FeedAction.ALLOW
                "allow_always" -> FeedAction.ALWAYS_ALLOW
                "reject_once" -> FeedAction.DENY
                "reject_always" -> FeedAction.ALWAYS_DENY
                else -> null
            }
        }.filter(::acceptsDecision)
    }

    fun swipeActions(read: Boolean): List<FeedAction> = when {
        !hasDestination -> listOf(FeedAction.DONE)
        needsInput && needsYou -> listOf(FeedAction.DONE, FeedAction.OPEN)
        needsYou && row.kind == AgentRowKind.PERMISSION ->
            listOfNotNull(
                listOf(FeedAction.DENY, FeedAction.ALWAYS_DENY).firstOrNull(::acceptsDecision),
                listOf(FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW).firstOrNull(::acceptsDecision),
            ).ifEmpty { listOf(FeedAction.OPEN) }
        needsYou -> listOfNotNull(FeedAction.DECLINE.takeIf(::acceptsDecision), FeedAction.ANSWER)
        else -> listOf(FeedAction.DONE, if (read) FeedAction.UNREAD else FeedAction.READ)
    }
}

internal enum class FeedAction(val title: String) {
    DONE("Done"), OPEN("Open"), DENY("Deny"), ALLOW("Allow"), DECLINE("Decline"),
    ALWAYS_ALLOW("Always allow"), ALWAYS_DENY("Always deny"), ANSWER("Answer"), READ("Read"), UNREAD("Unread"), MUTE("Mute this workspace"),
    COPY("Copy"), SHARE("Share"), REPLY("Reply")
}

internal data class FeedActionLink(val token: String, val action: FeedAction)
internal data class FeedAnswerLink(val token: String, val index: Int)

/** Parse only the action links created by cmux's signed notification builder.
 * The token is opaque and is resolved against the live Feed before submission. */
internal fun feedActionLink(start: String): FeedActionLink? {
    val prefix = "feed-action-"
    if (!start.startsWith(prefix)) return null
    val rest = start.removePrefix(prefix)
    val separator = rest.indexOf('-')
    if (separator <= 0 || separator == rest.lastIndex) return null
    val action = when (rest.substring(0, separator)) {
        "allow" -> FeedAction.ALLOW
        "always_allow" -> FeedAction.ALWAYS_ALLOW
        "deny" -> FeedAction.DENY
        "always_deny" -> FeedAction.ALWAYS_DENY
        else -> return null
    }
    val token = rest.substring(separator + 1)
        .takeIf { it.matches(Regex("[A-Za-z0-9._:-]{1,512}")) } ?: return null
    return FeedActionLink(token, action)
}

internal fun feedAnswerLink(start: String): FeedAnswerLink? {
    val prefix = "feed-answer-"
    if (!start.startsWith(prefix)) return null
    val rest = start.removePrefix(prefix)
    val separator = rest.indexOf('-')
    if (separator <= 0 || separator == rest.lastIndex) return null
    val index = rest.substring(0, separator).toIntOrNull()?.takeIf { it in 0..3 } ?: return null
    val token = rest.substring(separator + 1)
        .takeIf { it.matches(Regex("[A-Za-z0-9._:-]{1,512}")) } ?: return null
    return FeedAnswerLink(token, index)
}

internal enum class FeedFilter(val title: String) {
    ALL("All"), NEEDS_YOU("Needs you"), FINISHED("Finished"), ERRORS("Errors");

    fun accepts(post: FeedPost): Boolean = when (this) {
        ALL -> true
        NEEDS_YOU -> post.needsYou
        FINISHED -> post.row.kind == AgentRowKind.RESPONSE && !post.needsInput
        ERRORS -> post.row.kind == AgentRowKind.FAILED
    }
}

internal data class FeedStack(val head: FeedPost, val older: List<FeedPost>)

/** Navigation hints grant no authority. Only a unique item in this team's
 * actual Feed can be brought into view, even for an external cmux:// link. */
internal fun feedEventPost(token: String, posts: List<FeedPost>): FeedPost? = posts.singleOrNull { post ->
    val request = post.macRequest
    when {
        request != null -> token == request.eventId || token == macFeedToken(post.sourceMac, request.eventId)
        post.id == token || post.id == token.removePrefix("feed-") -> true
        else -> post.terminal && post.id == "term-${post.sourceMac}-${token.removePrefix("feed-")}"
    }
}

internal data class FeedEventPosition(val stack: Int, val item: Int, val expand: String? = null)

/** Each group contributes one head plus an optional fold control and its
 * children. The header always occupies lazy-list slot zero. */
internal fun feedEventPosition(stacks: List<FeedStack>, expanded: Set<String>, id: String): FeedEventPosition? {
    var slot = 1
    for ((index, group) in stacks.withIndex()) {
        if (group.head.id == id) return FeedEventPosition(index, slot)
        slot++
        if (group.older.isEmpty()) continue
        slot++
        val open = group.head.id in expanded || group.older.any { it.id in expanded }
        val child = group.older.indexOfFirst { it.id == id }
        if (child >= 0) return FeedEventPosition(index, slot + child, if (open) null else group.head.id)
        if (open) slot += group.older.size
    }
    return null
}

/** Only consecutive updates from the same chat may collapse. Never hide a pending interaction. */
internal fun feedStacks(
    posts: List<FeedPost>,
    filter: FeedFilter,
    done: Set<String>,
    muted: Set<String>,
    active: Set<String>,
): List<FeedStack> {
    val shown = posts.filter { it.id !in done && it.workspaceId !in muted && filter.accepts(it) }
    val groups = mutableListOf<FeedStack>()
    var first = 0
    while (first < shown.size) {
        val head = shown[first]
        var end = first + 1
        if (!head.needsYou && head.id !in active) {
            while (end < shown.size) {
                val next = shown[end]
                if (next.needsYou || next.id in active || next.sourceMac != head.sourceMac ||
                    next.workspaceId != head.workspaceId || next.tabId != head.tabId) break
                end++
            }
        }
        groups += FeedStack(head, shown.subList(first + 1, end))
        first = end
    }
    return groups
}

/** The demo's event stream uses the same scenes as FeedMockData.swift. */
internal object FeedSamples {
    val questions = listOf(
        AgentAsk("channel", "Release", "Which channel should this build go to first?", listOf(
            AgentChoice("nightly", "Nightly", "Everyone on nightly gets it tonight."),
            AgentChoice("rc", "Release candidate", "Cut rc2 and ask the team to dogfood."),
            AgentChoice("testflight", "TestFlight only"),
        )),
        AgentAsk("notes", "Changelog", "Which items belong in the changelog?", listOf(
            AgentChoice("transport", "Switchable transport"),
            AgentChoice("feed", "Feed inline answers"),
            AgentChoice("diff", "Diff viewer"),
        ), multiple = true),
        AgentAsk("notify", "Notify", "Post the release note to the team channel?", listOf(
            AgentChoice("yes", "Yes, post it"), AgentChoice("no", "No, I'll post it"),
        ), allowsOther = false),
    )

    fun posts(now: Long): List<FeedPost> {
        fun response(
            id: String, ago: Int, text: String, prompt: String? = null, space: String = "cmux",
            kind: AgentRowKind = AgentRowKind.RESPONSE, detail: String = "",
        ): FeedPost {
            val web = space == "cmux.com"
            return FeedPost(
                id, "MacBook Pro", space, when {
                    web -> "t-codex"
                    space == "cmux-next-ios" -> "t-ios-claude"
                    else -> "t-claude"
                },
                if (web) "Codex" else "Claude",
                if (kind == AgentRowKind.PERMISSION) AgentRow(
                    id, kind, text, detail, permissionId = "feed-perm-deploy",
                    allowOptionId = "allow", rejectOptionId = "deny",
                    permissionOptions = linkedMapOf("allow_once" to "allow", "allow_always" to "always", "reject_once" to "deny"),
                ) else AgentRow(id, kind, text, detail, if (kind == AgentRowKind.QUESTION) questions else emptyList()),
                now - ago * 1000L, prompt,
            )
        }
        return listOf(
            response("f-question", 50,
                "The release branch is green: **412 tests pass** and the dogfood build is signed. Before I tag it I need three decisions.",
                "Cut a release once CI is green on feat-cmux-next-ios", kind = AgentRowKind.QUESTION),
            response("f-pricing", 240, """
                Fixed the pricing table overflow on small screens. The grid now wraps instead of forcing three columns:

                ```diff
                - grid-template-columns: repeat(3, 1fr);
                + grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
                ```

                | Device | Before | After |
                | --- | --- | --- |
                | iPhone SE | clipped | 1 column |
                | iPhone 17 Pro | clipped | 1 column |
                | iPad mini | 3 columns | 2 columns |

                I also checked dark mode and the annual toggle. Both render correctly. All **14** tests pass and Lighthouse stays at 98.
            """.trimIndent(), "the pricing page breaks on iPhone SE", "cmux.com"),
            response("f-permission", 420,
                "I'm ready to deploy the pricing fix to **staging**. This publishes the Worker and purges the cache for `/pricing`.",
                "ship it to staging when the tests pass", "cmux.com", AgentRowKind.PERMISSION,
                "bunx wrangler deploy --env staging"),
            response("f-math", 900, """
                The reconnect backoff now follows a capped exponential with jitter:

                ${'$'}${'$'}
                d_n = \min\left(d_{\max},\; d_0 \cdot 2^{n}\right) \cdot (1 + \epsilon), \quad \epsilon \sim \mathcal{U}(-0.2, 0.2)
                ${'$'}${'$'}

                With ${'$'}d_0 = 250\,\text{ms}${'$'} and ${'$'}d_{\max} = 8\,\text{s}${'$'} the fifth retry waits about ${'$'}4\,\text{s}${'$'}. The expected total before giving up is

                ${'$'}${'$'}
                \mathbb{E}[T] = \sum_{n=0}^{N-1} \min(d_{\max}, d_0 2^n) \approx 23.75\,\text{s}
                ${'$'}${'$'}

                I added `BackoffTests` covering the cap and the jitter bounds.
            """.trimIndent(),
                "why does reconnect hammer the relay after sleep?"),
            response("f-run-4", 960, "**Finished:** the workspaces list is redesigned. Rows show the agent's status and the branch, and the list keeps its place when a workspace changes.",
                "Redesign the workspaces list", "cmux-next-ios"),
            response("f-run-3", 1080, "All **38** list tests pass on the simulator. Recording the before and after next.", space = "cmux-next-ios"),
            response("f-run-2", 1200, "The rows are laid out. Wiring the status dot and unread badge now.", space = "cmux-next-ios"),
            response("f-run-1", 1320, "Starting with the row layout. One line each for the title and last activity.", space = "cmux-next-ios"),
            response("f-finished", 1600, "Extracted `LinkDialer` into `CmuxMobileTransport`. Swift and Rust tests pass.",
                "Make the transport layer switchable"),
            response("f-failed", 2400, "The checkout test timed out while waiting for the payment form. Want me to retry?",
                "run the e2e suite", "cmux.com", AgentRowKind.FAILED),
            response("f-long", 3600, AgentExamples.history[1].text, "Walk me through the frame format."),
            response("f-agent-quote", 5400, "I kept the old route as a redirect so cached links still work.",
                "Should I keep the old route as a redirect?", "cmux.com").copy(fromAgent = true),
        )
    }

    fun arrivals(now: Long) = listOf(
        FeedPost("live-review", "MacBook Pro", "cmux", "t-claude", "Claude",
            AgentRow("live-review", AgentRowKind.RESPONSE, "**Review ready.** The diff viewer supports split view, hunk expansion and viewed checkmarks."), now),
        FeedPost("live-lint", "MacBook Pro", "cmux.com", "t-codex", "Codex",
            AgentRow("live-lint", AgentRowKind.RESPONSE, "Lint is clean after the import fix."), now - 1000L),
    )
}
