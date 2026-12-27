package dev.cmux.android

import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** Message mutation limits match CmuxConversationCore.ConversationStore. */
internal const val chiefEditWindowMs: Long = 15 * 60 * 1000L
internal const val chiefUndoSendWindowMs: Long = 2 * 60 * 1000L
internal const val chiefMaxEdits: Int = 5

/** A message may be edited only while it is the sender's plain text row. */
internal fun chiefCanEdit(row: ChiefBubble, nowMs: Long): Boolean {
    val age = row.createdAtMs?.let { nowMs - it } ?: return false
    return row.mine && row.seq != null && !row.retracted &&
        row.attachment == null && row.files.isEmpty() && !row.hasAttachment && !row.hasPoll && !row.isNotice &&
        row.editCount < chiefMaxEdits && age >= 0L && age < chiefEditWindowMs
}

/** Undo Send is sender-only, excludes notices, and is valid for two minutes.
 * Pending rows have no server sequence and are handled by the outbox path. */
internal fun chiefCanUnsend(row: ChiefBubble, nowMs: Long): Boolean {
    val age = row.createdAtMs?.let { nowMs - it } ?: return false
    return row.mine && row.seq != null && !row.retracted && !row.isNotice &&
        age >= 0L && age < chiefUndoSendWindowMs
}

internal data class ChiefBubble(
    val id: String,
    val body: String,
    val mine: Boolean = false,
    val time: String = "",
    val stamp: String? = null,
    val seq: Long? = null,
    val clientId: String? = null,
    val replyTo: String? = null,
    val tapback: String? = null,
    val attachment: String? = null,
    /** Local picker URIs on a pending outgoing row. Remote rows use `files`. */
    val localAttachments: List<String> = emptyList(),
    val files: List<JSONObject> = emptyList(),
    val delivery: String? = null,
    val retry: Boolean = false,
    // Metadata for protocol validation and cache exclusion. The prompts appear in body once.
    val pendingQuestions: List<ChiefQuestion> = emptyList(),
    val myReaction: String? = null,
    val retracted: Boolean = false,
    val failedTurn: String? = null,
    val originalParts: JSONArray? = null,
    // Demo-only dated receipt. Live receipts come from the Rust read cursor.
    val readAt: String? = null,
    // Wire metadata used to enforce the same edit and Undo Send windows as iOS.
    val createdAtMs: Long? = null,
    val editedAtMs: Long? = null,
    val editCount: Int = 0,
    val hasPoll: Boolean = false,
    val hasAttachment: Boolean = false,
    val isNotice: Boolean = false,
)

internal data class ChiefSkill(val name: String, val detail: String)

internal fun chiefSkills(draft: String, caret: Int, skills: List<ChiefSkill>): List<ChiefSkill> {
    val command = draft.takeWhile { !it.isWhitespace() }
    if (caret !in 1..command.length || !command.startsWith('/') || '/' in command.drop(1)) return emptyList()
    val query = command.drop(1).lowercase()
    return skills.mapNotNull { skill ->
        val name = skill.name.lowercase()
        val rank = when {
            name.startsWith(query) -> 0
            name.split('-', '_', ':', '.').any { it.startsWith(query) } -> 1
            query in name -> 2
            skill.detail.contains(query, ignoreCase = true) -> 3
            else -> return@mapNotNull null
        }
        rank to skill
    }.sortedBy { it.first }.map { it.second }
}

internal fun JSONArray?.chiefObjects(): List<JSONObject> =
    if (this == null) emptyList() else (0 until length()).mapNotNull { optJSONObject(it) }

internal fun chiefId(summaries: JSONArray?): String? =
    summaries.chiefObjects().filter { summary ->
        val people = summary.optJSONArray("participants").chiefObjects().map { it.optString("id") }
        "agent_mux" in people && "user_local" in people && !summary.text("id").isNullOrBlank()
    }.minWithOrNull(compareBy({ it.optString("created_at") }, { it.optString("id") }))?.text("id")

internal data class ChiefEngine(
    val harness: String = "",
    val compact: String = "claude",
    val classifier: String = "",
    val skills: List<ChiefSkill> = emptyList(),
    val avatar: String = "C",
    val options: ChiefInfoOptions = ChiefInfoOptions(),
) {
    private val names = mapOf("claude" to "Anthropic (Claude)", "codex" to "OpenAI (Codex)", "gemini" to "Google (Gemini)")
    private val services = if (harness.isBlank()) setOf("unknown") else
        listOf(harness, compact, classifier).filter { it.isNotBlank() }.toSet()
    val known = services.all(names::containsKey)
    val consentScope = when {
        harness.isBlank() -> setOf("unknown")
        known -> services.map { "provider:$it" }.toSet()
        else -> services.map { "harness:$it" }.toSet()
    }
    val providerLabel = if (known)
        services.mapNotNull { names[it] }.joinToString(" and ")
    else "the AI service of the coding agent Chief uses on your Mac"
    val consentKey = consentScope.sorted().joinToString("/") { "${it.length}-$it" }

    companion object {
        fun read(report: JSONObject): ChiefEngine {
            val engine = report.optJSONObject("engine")
            fun role(name: String) = engine?.text(name)?.trim()?.takeUnless { it == "default" }
            return ChiefEngine(
                role("harness").orEmpty(), role("compactor_harness") ?: "claude",
                role("classifier_harness").orEmpty(),
                report.optJSONObject("offered")?.optJSONArray("skills").chiefObjects().mapNotNull {
                    ChiefSkill(it.text("name") ?: return@mapNotNull null, it.optString("description"))
                },
                chiefAvatar(report.text("avatar")),
                ChiefInfoOptions.read(report),
            )
        }
    }
}

internal fun chiefAvatar(raw: String?): String {
    val text = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return "C"
    if (text.any { it == '/' || it == '\\' || it.isISOControl() } ||
        text.substringAfterLast('.', "").lowercase() in setOf("png","jpg","jpeg","heic","heif","gif","webp","tif","tiff","bmp","svg")) return "C"
    val clusters = java.text.BreakIterator.getCharacterInstance().apply { setText(text) }
    val end = clusters.next(2)
    return if (end == java.text.BreakIterator.DONE) text else text.substring(0, end)
}

private val chiefClock = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withZone(ZoneId.systemDefault())
internal fun chiefTime(now: Instant = Instant.now()): String = chiefClock.format(now)

internal val chiefTapbacks = linkedMapOf("love" to "❤️", "like" to "👍", "dislike" to "👎", "laugh" to "😂", "emphasize" to "‼️", "question" to "❓")

private val failureNote = Regex("""(^|\r?\n)[\t ]*\(turn (failed|refused)\b.*""", RegexOption.DOT_MATCHES_ALL)
internal fun chiefFailure(body: String): String? {
    val failure = failureNote.find(body)?.value ?: return null
    // An address may contain digits that happen to look like an HTTP status.
    val issue = failure.replace(Regex("""\S+://\S+|\S+:\d{2,5}\b"""), "").lowercase()
    fun mentions(vararg words: String) = words.any { it in issue }
    return when {
        mentions("429", "quota", "rate limit", "too many requests", "overloaded", "at capacity", "529") ->
            "Chief’s model is busy."
        mentions("api error: 5", " 50", "timeout", "timed out", "network", "connection", "unreachable") ->
            "Chief couldn’t reach its model."
        mentions("401", "403", "unauthorized", "forbidden", "sign in", "authentication", "not logged in") ->
            "Sign in to Chief’s model on your Mac."
        else -> "Chief couldn’t finish this reply."
    }
}

internal fun safeChiefBody(body: String): String {
    val failure = chiefFailure(body) ?: return body
    return failureNote.replace(body) { it.groupValues[1] + failure }
}

internal fun chiefBubble(row: JSONObject, peerId: String = "agent_mux"): ChiefBubble? {
    val id = row.text("id") ?: return null
    val author = row.text("author") ?: return null
    val seq = (row.opt("seq") as? Number)?.toLong() ?: return null
    val createdAtMs = row.text("created_at")?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() }
    val time = createdAtMs?.let { runCatching { chiefTime(Instant.ofEpochMilli(it)) }.getOrNull() }.orEmpty()
    val editCount = row.optInt("edit_count", 0).coerceAtLeast(0)
    val editedAtMs = row.text("edited_at")?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() }
    val isNotice = row.optBoolean("notice", false) || row.optBoolean("is_notice", false) || row.optString("kind") == "notice"
    if (!row.isNull("retracted_at")) return ChiefBubble(id, "Message unsent", author == "user_local", time,
        seq = seq, clientId = row.text("client_msg_id"), retracted = true, createdAtMs = createdAtMs,
        editedAtMs = editedAtMs, editCount = editCount, isNotice = isNotice)
    val allParts = row.optJSONArray("parts")
    val parts = allParts.chiefObjects()
    val hasPoll = !row.isNull("poll") || parts.any { it.optString("type") == "poll" }
    val hasAttachment = parts.any { it.optString("type") == "attachment" }
    val questions = if (author == peerId && parts.size == allParts?.length()) {
        parts.mapIndexedNotNull(::chiefQuestion)
    } else emptyList()
    val text = parts.mapNotNull {
        when (it.optString("type")) {
            "text" -> it.opt("text") as? String
            "link_preview" -> it.opt("url") as? String
            "work" -> {
                val preview = it.opt("preview") as? String ?: "Working"
                val status = it.opt("status") as? String ?: "running"
                "$preview ($status)"
            }
            // ChiefWire.text joins the prompts in part order, including resolved questions.
            "question" -> it.optJSONArray("items").chiefObjects()
                .mapNotNull { item -> item.opt("prompt") as? String }.joinToString("\n")
            else -> null
        }
    }.filter { it.isNotEmpty() }.joinToString("\n")
    val marks = row.optJSONArray("reactions").chiefObjects()
    val reactions = marks.mapNotNull {
        val kind = it.optJSONObject("kind") ?: return@mapNotNull null
        kind.text("emoji") ?: chiefTapbacks[kind.optString("tapback")]
    }.joinToString("").ifEmpty { null }
    return ChiefBubble(
        id, if (author == peerId) safeChiefBody(text) else text, author == "user_local", time, seq = seq,
        clientId = row.text("client_msg_id"),
        replyTo = row.optJSONObject("reply_to")?.text("message_id"), tapback = reactions,
        pendingQuestions = questions,
        failedTurn = if (author == peerId) chiefFailure(text) else null,
        originalParts = allParts?.takeIf { author == "user_local" && it.length() == parts.size && it.length() > 0 },
        myReaction = marks.firstOrNull { it.text("author") == "user_local" }?.optJSONObject("kind")?.let {
            it.text("tapback")?.takeIf(chiefTapbacks::containsKey) ?: it.text("emoji")
        },
        files = parts.filter { it.optString("type") == "attachment" && it.text("hash") != null },
        createdAtMs = createdAtMs, editedAtMs = editedAtMs, editCount = editCount,
        hasPoll = hasPoll, hasAttachment = hasAttachment, isNotice = isNotice,
    )
}

internal data class ChiefDraft(
    val text: String,
    val uri: String?,
    val reply: String?,
    val client: String = UUID.randomUUID().toString(),
    val retryParts: JSONArray? = null,
    /** Additional local content URIs selected in one picker confirmation.
     * `uri` remains the first item for compatibility with persisted drafts and
     * existing callers. The protocol still receives ordinary attachment parts. */
    val uris: List<String> = emptyList(),
) {
    val localUris: List<String>
        get() = (listOfNotNull(uri) + uris).filter { it.isNotBlank() }.distinct()

    fun operation(attachment: JSONObject?, additionalAttachments: List<JSONObject> = emptyList()): JSONObject {
        val uploaded = buildList {
            attachment?.let(::add)
            addAll(additionalAttachments)
        }
        require(retryParts != null || localUris.size == uploaded.size)
        require(text.isNotBlank() || uploaded.isNotEmpty() || retryParts != null)
        val parts = retryParts ?: JSONArray()
        if (retryParts != null) {
            require(localUris.isEmpty() && uploaded.isEmpty() && chiefCanReplay(parts))
        } else {
            uploaded.forEach { parts.put(it) }
            if (text.isNotEmpty()) parts.put(JSONObject().put("type", "text").put("text", text))
        }
        val op = JSONObject().put("kind", "message.send").put("client_msg_id", client).put("parts", parts)
        reply?.let { op.put("reply_to", JSONObject().put("message_id", it).put("part_index", 0)) }
        return op
    }

    fun pending() = ChiefBubble(client, text, mine = true, time = chiefTime(), clientId = client, replyTo = reply,
        attachment = uri, localAttachments = localUris,
        files = retryParts.chiefObjects().filter { it.text("type") == "attachment" })
}

internal fun chiefCanReplay(parts: JSONArray): Boolean {
    val cells = parts.chiefObjects()
    return cells.isNotEmpty() && cells.size == parts.length() && cells.all {
        when (it.text("type")) {
            "attachment" -> it.text("hash")?.matches(Regex("[0-9a-f]{64}")) == true
            "text" -> it.text("text") != null
            else -> false
        }
    }
}

/** A new request to retry a failed model turn gets a new client id, unlike
 * an unacknowledged delivery. Preserve the original message's parts, including
 * the Mac's content-addressed attachments and any workspace mentions. */
internal fun chiefRetryTurn(rows: List<ChiefBubble>): ChiefDraft? {
    if (rows.lastOrNull()?.failedTurn == null) return null
    val request = rows.lastOrNull { it.mine && !it.retracted && it.seq != null } ?: return null
    val parts = request.originalParts ?: return null
    if (!chiefCanReplay(parts)) return null
    return ChiefDraft(request.body, null, request.replyTo, retryParts = parts)
}

/** Read receipts are shown only on the latest outgoing row. Live sessions use
 * peerRead from the Rust cursor, while the review fixture stores the dated
 * receipt on the row so screenshots exercise the iOS presentation. */
internal fun chiefShouldShowRead(row: ChiefBubble, newest: ChiefBubble?, peerRead: Long): Boolean =
    row.mine && row == newest && (row.readAt != null || row.seq != null && row.seq <= peerRead)

internal fun chiefDemoMarkRead(rows: List<ChiefBubble>, client: String, at: String): List<ChiefBubble> =
    rows.map { row -> if (row.clientId == client) row.copy(readAt = at) else row }

/** The review account's local thread. Never constructed by a signed-in live session. */
internal object ChiefSamples {
    val engine = ChiefEngine("claude", skills = listOf(
        ChiefSkill("plan", "Make a plan before starting"),
        ChiefSkill("review", "Review the changes"),
        ChiefSkill("explain", "Explain this code"),
    ))
    fun thread(scene: String): List<ChiefBubble> = buildList<ChiefBubble> {
        if (scene in setOf("chief-empty", "chief-loading", "chief-error", "chief-offline")) return@buildList
        add(ChiefBubble("previous", "The latest build is ready. All the tests passed.", time = "5:49 AM"))
        add(ChiefBubble("previous-question", "nice, anything waiting on me?", true, "5:50 AM"))
        add(ChiefBubble("question", "One thing: Claude in cmux wants to know which transport to default to on cellular. It's waiting for your answer in that session.", time = "5:50 AM"))
        add(ChiefBubble("request", "Can you start a Claude session on the cmux-next-ios workspace to build the workspaces tab?", true, "5:53 AM", "Today 5:53 AM"))
        add(ChiefBubble("started", "Started Claude in cmux-next-ios on cmux mini 2 with your note as the first prompt. I'll tell you when it needs you.", time = "5:53 AM"))
        add(ChiefBubble("finished", "Claude finished the TabsKit integration. It opened 3 files and ran the build: **BUILD SUCCEEDED**.", time = "5:54 AM"))
        add(ChiefBubble("thanks", "🙌 thanks", true, "5:54 AM", seq = 7, replyTo = "finished"))
        add(ChiefBubble("approval", "**Heads up:** Claude in cmux is asking to run `cargo test -p cmux-mobile-link`. Want me to allow it?", time = "5:55 AM"))
        if (scene == "chief-typing") {
            add(ChiefBubble("status", "Status?", mine = true, time = "5:56 AM", stamp = "Today 5:56 AM", seq = 9))
        }
        when (scene) {
            "chief-media" -> add(ChiefBubble("orphan", "Still can’t answer that.", mine = false, replyTo = "unloaded"))
            "chief-history" -> {
                clear()
                for (n in 1L..120L) add(ChiefBubble("h$n", "Message $n", mine = n % 3L == 0L, seq = n, time = "12:00 PM"))
            }
            "chief-markdown" -> add(ChiefBubble("markdown", "## Build results\n\n| Target | Result |\n|---|---|\n| Android | Passed |\n| iOS | Passed |\n\n```sh\ncargo test -p cmux-mobile-link\n```"))
            "chief-question" -> {
                // Use the wire projection so this scene exercises the same row as the Mac's live reply.
                removeAt(lastIndex)
                add(requireNotNull(chiefBubble(JSONObject("""{
                    "id":"ask","seq":8,"author":"agent_mux","parts":[
                      {"type":"question","session":"chief","state":{"kind":"pending"},
                       "items":[{"id":"allow","header":"Permission","allows_other":false,
                         "prompt":"Allow Claude in cmux to run cargo test -p cmux-mobile-link?",
                         "options":[{"id":"allow","label":"Allow"},{"id":"deny","label":"Don't Allow"}]}]}
                    ]
                }"""))))
            }
            "chief-turn-failed", "chief-turn-failed-dark" -> {
                val text = when (scene) {
                    "chief-turn-failed-dark" -> "Failure retry check dark"
                    else -> "Failure retry check light"
                }
                add(ChiefBubble("ask-again", text, mine = true, seq = 9,
                    originalParts = JSONArray().put(JSONObject().put("type", "text").put("text", text))))
                add(ChiefBubble("failed-reply", "Chief couldn't finish this reply.", seq = 10, failedTurn = "Chief didn't finish"))
            }
            "chief-failed" -> add(ChiefBubble("failed", "Can you try the build again?", true, delivery = "Not Delivered", retry = true))
            else -> Unit
        }
    }.map { row ->
        // The review backend timestamps its rows. Give demo-only fixtures the same
        // bounded metadata so mutation menus exercise the exact permission checks.
        if (row.mine && row.seq != null && row.createdAtMs == null) {
            row.copy(createdAtMs = System.currentTimeMillis() - 60_000L)
        } else row
    }
}
