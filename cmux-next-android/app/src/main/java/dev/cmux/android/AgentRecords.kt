package dev.cmux.android

import java.net.URI
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

private fun JSONArray?.objectsForAgent() = if (this == null) emptyList()
    else (0 until length()).mapNotNull { optJSONObject(it) }

// This identifies the exact displayed request when the Mac is checked again after a tap.
// Never keep raw permission payloads or their signing material in the transcript.
internal fun agentRequestDigest(request: JSONObject): String? {
    fun canonical(value: Any?, depth: Int): String {
        require(depth <= 32)
        return when (value) {
            is JSONObject -> value.keys().asSequence().sorted().joinToString(",", "{", "}") {
                JSONObject.quote(it) + ":" + canonical(value.opt(it), depth + 1)
            }
            is JSONArray -> (0 until value.length()).joinToString(",", "[", "]") {
                canonical(value.opt(it), depth + 1)
            }
            is String -> JSONObject.quote(value)
            else -> value.toString()
        }
    }
    return try {
        val bytes = canonical(request, 0).toByteArray()
        java.util.Base64.getEncoder().encodeToString(MessageDigest.getInstance("SHA-256").digest(bytes))
    } catch (_: IllegalArgumentException) {
        null
    }
}

private fun agentQuestions(values: JSONArray, harness: String, normalized: Boolean): List<AgentAsk>? {
    val items = mutableListOf<AgentAsk>()
    for (index in 0 until values.length()) {
        val value = values.optJSONObject(index) ?: return null
        val prompt = value.text(if (normalized) "prompt" else "question") ?: return null
        val id = if (!normalized && harness == "claude") "q$index" else value.text("id") ?: "q$index"
        val choices = mutableListOf<AgentChoice>()
        val ids = mutableSetOf<String>()
        val nextSuffix = mutableMapOf<String, Int>()
        val options = value.optJSONArray("options") ?: JSONArray()
        for (i in 0 until options.length()) {
            val option = options.optJSONObject(i) ?: return null
            val label = option.text("label") ?: return null
            val base = if (normalized) option.text("id") ?: return null else label
            var optionId = base
            var suffix = nextSuffix[base] ?: 2
            while (!ids.add(optionId)) {
                if (normalized) return null
                optionId = "$base#${suffix++}"
            }
            nextSuffix[base] = suffix
            choices.add(AgentChoice(optionId, label, option.text("detail") ?: option.text("description").orEmpty()))
        }
        val allowsOther = when {
            normalized -> value.optBoolean("allowsOther", true)
            harness == "codex" -> options.length() == 0 || value.optBoolean("isOther")
            else -> true
        }
        if (choices.isEmpty() && !allowsOther) return null
        items.add(AgentAsk(id, value.text("header").orEmpty(), prompt, choices, value.optBoolean("multiSelect"), allowsOther))
    }
    return items.takeIf { it.isNotEmpty() && it.distinctBy(AgentAsk::id).size == it.size }
}

private fun JSONObject.agentCommand(): String? {
    text("command")?.let { return it }
    val argv = optJSONArray("command") ?: return null
    return (0 until argv.length()).mapNotNull { argv.opt(it) as? String }.joinToString(" ").ifBlank { null }
}

/** Mirrors the permission precedence of CmuxAgentQuestion's AgentQuestion+Permission. */
internal fun agentPermissionRow(permissionId: String, request: JSONObject): AgentRow {
    val key = "permission:$permissionId"
    val unsupported = AgentRow(key, AgentRowKind.NOTICE, "Review this request on your Mac.")
    if (permissionId.isBlank()) return unsupported
    val tool = request.optJSONObject("toolCall") ?: return unsupported
    val input = tool.optJSONObject("rawInput")
    val meta = tool.optJSONObject("_meta")
    val mux = meta?.optJSONObject("acpmux")
    val claude = meta?.optJSONObject("claude")
    val normalized = mux?.optJSONObject("question")
    val raw = input?.optJSONArray("questions")
    val options = request.optJSONArray("options").objectsForAgent()
    val title = tool.text("title")
    val harness: String?
    val questions: List<AgentAsk>
    when {
        normalized != null -> {
            harness = normalized.text("harness") ?: "acp"
            questions = agentQuestions(normalized.optJSONArray("items") ?: return unsupported, harness, true)
                ?: return unsupported
        }
        raw != null || claude?.text("tool") == "AskUserQuestion" -> {
            if (raw == null) return unsupported
            harness = when {
                claude?.text("tool") == "AskUserQuestion" -> "claude"
                meta?.has("codex") == true || raw.objectsForAgent().any { it.text("id") != null } -> "codex"
                else -> "claude"
            }
            questions = agentQuestions(raw, harness, false) ?: return unsupported
        }
        mux?.optBoolean("interactive") == true || claude?.optBoolean("interactive") == true -> {
            harness = "acp"
            val choices = options.mapNotNull { option ->
                val id = option.text("optionId") ?: return@mapNotNull null
                AgentChoice(id, option.text("name") ?: id)
            }
            if (choices.isEmpty() || choices.distinctBy { it.id }.size != choices.size) return unsupported
            questions = listOf(AgentAsk("q0", "", title ?: return unsupported, choices, allowsOther = false))
        }
        else -> {
            harness = null
            questions = emptyList()
        }
    }
    val detail = mux?.optJSONObject("plan")?.text("markdown")
        ?: input?.text("plan") ?: input?.agentCommand() ?: input?.text("file_path")
        ?: input?.text("path") ?: tool.agentOutput()
    val subject = questions.firstOrNull()?.prompt ?: title ?: return unsupported
    // Never let a duplicate ID or ambiguous kind authorize a different choice.
    val knownKinds = setOf("allow_once", "allow_always", "reject_once", "reject_always")
    val ids = options.groupingBy { it.text("optionId") }.eachCount()
    val kinds = options.groupingBy { it.text("kind") }.eachCount()
    val offered = buildMap<String, String> {
        for (option in options) {
            val kind = option.text("kind") ?: continue
            val optionId = option.text("optionId") ?: continue
            if (kind !in knownKinds) continue
            if (ids[optionId] == 1 && kinds[kind] == 1) put(kind, optionId)
        }
    }
    return AgentRow(
        key, if (questions.isEmpty()) AgentRowKind.PERMISSION else AgentRowKind.QUESTION,
        subject, listOfNotNull(request.text("cwd"), detail).joinToString("\n"),
        questions = questions, permissionId = permissionId, questionHarness = harness,
        allowOptionId = offered["allow_once"],
        rejectOptionId = offered["reject_once"],
        permissionOptions = if (questions.isEmpty()) offered else emptyMap(),
        permissionFingerprint = agentRequestDigest(request) ?: return unsupported,
    )
}

/** Keep base64 out of row dumps. The view decodes the compressed bytes off the main thread. */
internal class AgentToolImage(val data: String, val mimeType: String)

private val imageTypes = setOf("image/png", "image/jpeg", "image/gif", "image/webp")
private const val maxImageLength = 8 * 1024 * 1024

private fun JSONArray.agentImages(): List<AgentToolImage> = buildList<AgentToolImage> {
    for (i in 0 until length()) {
        val item = optJSONObject(i) ?: continue
        val block = item.optJSONObject("content") ?: item
        if (block.text("type") != "image") continue
        val type = block.text("mimeType") ?: continue
        val data = block.opt("data") as? String ?: continue
        if (type !in imageTypes || data.isEmpty() || data.length > maxImageLength) continue
        // Base64 must be ASCII. This bounds the byte count without copying an untrusted payload.
        if (data.any { it.code > 127 } || any { it.data == data }) continue
        add(AgentToolImage(data, type))
        if (size == 4) break
    }
}

private fun JSONArray.agentText(): String = objectsForAgent().mapNotNull { item ->
    val block = item.optJSONObject("content") ?: item
    if (block.text("type") == "text") block.opt("text") as? String else null
}.joinToString("\n")

private fun JSONObject.rawToolText(): String? {
    val output = optJSONObject("rawOutput")
    return (output?.opt("formatted_output") as? String)?.takeUnless { it.isEmpty() }
        ?: text("rawOutput") ?: output?.text("stdout") ?: output?.text("stderr")
}

private fun JSONObject.agentOutput(): String? {
    val content = optJSONArray("content").objectsForAgent().mapNotNull { node ->
        val block = node.optJSONObject("content") ?: node
        when (block.text("type")) {
            "text" -> block.text("text")
            "diff" -> listOfNotNull(block.text("path"), block.text("newText")).joinToString("\n")
            "image" -> "Image"
            else -> null
        }
    }
    return if (content.isEmpty()) rawToolText() else content.joinToString("\n")
}

/** Content and rawOutput are snapshots. pi's terminal data alone is incremental. */
private fun JSONObject.toolOutputCut(): AgentToolOutputCut? {
    val cut = optJSONObject("_meta")?.optJSONObject("acpmux")?.optJSONObject("cut") ?: return null
    val bytes = cut.optLong("bytes", -1L)
    val seq = cut.optLong("seq", -1L)
    return if (bytes >= 0L && seq > 0L) AgentToolOutputCut(bytes, seq) else null
}

private class ToolOutput {
    private var content = ""
    private var raw: String? = null
    private val terminal = StringBuilder()
    private var status: String? = null
    private var exit: Int? = null
    val patchIds = mutableSetOf<String>()

    fun apply(update: JSONObject, row: AgentRow): AgentRow {
        val blocks = update.optJSONArray("content")
        if (blocks != null) content = blocks.agentText()
        val cut = update.toolOutputCut()
        status = update.text("status") ?: status
        if (!update.isNull("rawOutput")) {
            raw = update.rawToolText()
            val output = update.optJSONObject("rawOutput")
            exit = ((output?.opt("exit_code") ?: output?.opt("exitCode")) as? Number)?.toInt()
        }
        val part = update.opt("terminalOutput") as? String
            ?: update.optJSONObject("_meta")?.optJSONObject("terminal_output")?.opt("data") as? String
        if (part != null) terminal.append(part)
        val input = update.optJSONObject("rawInput")
        val argv = input?.optJSONArray("command")
        val command = when {
            input == null -> row.toolCommand
            argv != null && argv.length() == 3 && argv.optString(0) in setOf("sh", "bash", "zsh")
                && argv.optString(1).startsWith("-") -> argv.opt(2) as? String
            else -> input.agentCommand()
        }
        val failed = (exit ?: 0) != 0 || status == "failed"
        val heading = update.text("title") ?: row.text
        val failedEdit = failed && (heading.startsWith("Edited", true) || heading.startsWith("Edit ", true) ||
            update.text("kind") == "edit" || patchIds.isNotEmpty())
        return row.copy(
            text = if (failedEdit) "Edit failed" else heading,
            detail = content.ifEmpty { raw ?: terminal.toString() },
            resolved = if (failed) "failed" else status,
            toolCommand = command,
            toolImages = blocks?.agentImages() ?: row.toolImages,
            toolCallId = row.toolCallId ?: update.text("toolCallId"),
            outputCut = cut ?: if (blocks != null) null else row.outputCut,
        )
    }
}

private val backgroundExit = Regex("""\(exit (-?\d+)[;)]""")

private class BackgroundTurn(val line: AgentRow, val failed: Boolean) {
    val held = linkedSetOf<String>()

    fun quiet(items: List<AgentRow>): Boolean {
        if (failed) return false
        val reply = items.asSequence().filter { it.kind == AgentRowKind.RESPONSE }
            .map { it.text.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
        return reply.codePointCount(0, reply.length) <= 160 && '?' !in reply && "://" !in reply &&
            reply.lineSequence().count { it.isNotBlank() } <= 1
    }

    fun folded(items: List<AgentRow>): AgentRow = line.copy(
        detail = items.joinToString("\n\n") { it.text },
        childRows = items,
    )
}

private fun JSONObject.backgroundTurn(turn: String, prompt: String, provenance: JSONObject?): BackgroundTurn? {
    if (optBoolean("steer") || text("promptId")?.startsWith("bg-done-") != true ||
        provenance?.text("kind") != "notice") return null
    val task = provenance.text("bgTaskId") ?: return null
    val name = provenance.text("bgTaskDescription") ?: task
    val notice = provenance.optJSONObject("notice")
    val title = notice?.text("title").orEmpty()
    val exit = backgroundExit.find(title)?.groupValues?.get(1)?.toIntOrNull()
    val outcome = notice?.text("outcome")
    val unverified = outcome == "unverified" || (outcome == null && exit == 0 && "(exit 0;" in title)
    val failed = if (outcome != null) outcome == "failed"
        else !unverified && (notice?.text("severity") == "warn" || (exit != null && exit != 0))
    val line = when {
        failed && exit != null && exit != 0 -> "Background task failed: $name · Exit $exit"
        failed -> "Background task failed: $name"
        unverified -> "Background task finished, exit not verified: $name"
        else -> "Background task finished: $name"
    }
    return BackgroundTurn(AgentRow("prompt:$prompt", AgentRowKind.NOTICE, line, promptId = prompt, turnId = turn), failed)
}

private data class Incoming(
    val sender: String,
    val body: String,
    val parts: List<Pair<String, String>> = emptyList(),
    val unverified: Boolean = false,
    val edited: Boolean = false,
    val harness: String? = null,
)

private val chiefID = Regex("agent_[A-Za-z0-9_-]{1,58}")
private val relayHeader = Regex("""\[message ([a-zA-Z0-9_-]{4,64}) from (.+) \(an agent, not Leo\), relayed by .+""")

// Only strip a complete broker envelope on records attributed to other agents.
private fun String.withoutRelay(): String {
    if (!startsWith("[message ")) return this
    val first = substringBefore('\n')
    val match = relayHeader.matchEntire(first) ?: return this
    val end = "[end of message ${match.groupValues[1]}]"
    if (match.groupValues[2].isBlank() || !first.endsWith("; its text ends at \"$end\"]") || !endsWith("\n$end")) return this
    return substringAfter('\n').removeSuffix(end).trim()
}

private fun List<Incoming>.combined(): Incoming {
    if (size == 1) return single()
    val names = map { it.sender }.distinct()
    val heading = names.take(3).joinToString(", ") + if (names.size > 3) " +" + (names.size - 3) else ""
    return Incoming(heading, joinToString("\n\n") { it.sender + ": " + it.body }, map { it.sender to it.body })
}

private val digestHeader = Regex("""\[agent message \d+ of \d+] from (.+)""")

private val signatureApp = Regex("""^\[from ([^\]\n]{1,110})\]\s+(\S[\s\S]*)$""")
private val signatureBracket = Regex("""^\[([^\]\n]{1,64})\]\s+(\S[\s\S]*)$""")
private val signatureFrom = Regex("""^From ([\w@/:-]+(?:\.[\w@/:-]+)*)[:.]\s+(\S[\s\S]*)$""")
private val envelopeName = Regex("""[\w.@:]+(?:[-/][\w.@:]+)+""")
private val bracketName = Regex("""[\w.@/:-]+(?: [\w.@/:-]+){0,3}""")
private val reservedName = Regex("""^(Request interrupted|Subagent hand-back|cmux agent message)""")
private val senderWhitespace = Regex("""\s+""")

/** Only run on records attributed by the broker. A signature can change the displayed
 * name, never the identity, Chief attribution, or trust of the underlying message. */
private fun incomingMessage(sender: String, text: String, unverified: Boolean = false): Incoming {
    val words = text.trim()
    fun folded(s: String) = s.trim().lowercase().replace(senderWhitespace, " ")
    fun namesSender(name: String): Boolean {
        val full = folded(sender)
        val said = folded(name)
        return full.isNotEmpty() && said.isNotEmpty() && (full == said ||
            full.substringAfterLast('/') == said || said.substringAfterLast('/') == full)
    }
    fun named(name: String, rest: String, appLabel: Boolean = false): Incoming? {
        if (name.isBlank() || rest.isBlank()) return null
        val same = namesSender(name)
        if (!appLabel && !same && (name != name.lowercase() || name.none { it in 'a'..'z' } ||
                !envelopeName.matches(name))) return null
        return Incoming(if (same) sender else name, rest.trim(), unverified = unverified)
    }
    if (words.startsWith('[') || words.startsWith("From ")) {
        signatureApp.matchEntire(words)?.destructured?.let { (label, rest) ->
            val name = label.split('›').map { it.trim() }.filter { it.isNotEmpty() }.joinToString(" · ")
            named(name, rest, appLabel = true)?.let { return it }
        }
        signatureBracket.matchEntire(words)?.destructured?.let { (label, rest) ->
            val name = label.trim()
            if (bracketName.matches(name) && !reservedName.containsMatchIn(name)) {
                named(name, rest)?.let { return it }
            }
        }
        signatureFrom.matchEntire(words)?.destructured?.let { (name, rest) ->
            named(name, rest)?.let { return it }
        }
    }
    return Incoming(sender.ifBlank { "Unverified sender" }, words, unverified = unverified)
}

/** Typed labels in a person's own prompt can never turn that prompt into another sender's card. */
private fun JSONObject.incoming(body: String): Incoming? {
    val from = text("from")
    val name = text("fromName") ?: from
    val words = when (text("kind")) {
        "unverified", "notice", "agent_message", "session_message", "subsession_message", "task_result", "lane_report" -> body.trim().withoutRelay()
        else -> body.trim()
    }
    return (when (text("kind")) {
        "person_message", "auto_resume" -> null
        "unverified" -> incomingMessage("", words, unverified = true)
        "notice" -> {
            val notice = optJSONObject("notice")
            val sender = notice?.text("sender") ?: name ?: return null
            val title = notice?.text("title") ?: return Incoming(sender, words)
            val lines = words.lines().toMutableList()
            if (lines.firstOrNull()?.startsWith("[notice from ") == true) lines.removeAt(0)
            val links = notice.optJSONArray("links").objectsForAgent().mapNotNull { link ->
                val url = link.text("url")?.takeIf { it.startsWith("https://") && it.none(Char::isWhitespace) } ?: return@mapNotNull null
                val label = link.text("label")?.replace("]", "") ?: url
                "[$label]($url)"
            }
            if (lines.lastOrNull()?.startsWith("Links: ") == true) lines.removeAt(lines.lastIndex)
            Incoming(sender, listOf("**$title**", lines.joinToString("\n").trim(), links.joinToString(" · "))
                .filter { it.isNotEmpty() }.joinToString("\n\n"))
        }
        "agent_message" -> {
            val id = text("msgId")
            val lines = words.lines()
            val start = lines.indexOf("---")
            val enclosed = id != null && start >= 2 && lines.first().startsWith("[cmux agent message") &&
                lines[1] == "Message id: $id" && lines.last() == "--- end of message $id ---"
            if (from == null) return null
            incomingMessage(name ?: from, if (enclosed) lines.subList(start + 1, lines.lastIndex).joinToString("\n").trim() else words)
        }
        "session_message", "subsession_message", "task_result", "lane_report" ->
            if (from == null) null else incomingMessage(text("fromShortName") ?: name ?: from, words)
        "inbox_notice" -> optJSONArray("threads").objectsForAgent().flatMap { thread ->
            val senders = thread.optJSONArray("from") ?: JSONArray()
            val sender = (0 until senders.length()).mapNotNull { senders.opt(it) as? String }.joinToString(", ")
            val entries = thread.optJSONArray("messages").objectsForAgent()
            if (entries.isEmpty()) listOfNotNull(thread.text("preview")?.let { Incoming(sender, it) })
            else entries.mapNotNull { message -> message.text("text")?.let { incomingMessage(message.text("from") ?: sender, it.withoutRelay()) } }
        }.combined()
        "agent_digest" -> {
            val parts = mutableListOf<Incoming>()
            var author: String? = null
            val part = StringBuilder()
            for (line in words.lineSequence()) {
                val heading = digestHeader.matchEntire(line)?.groupValues?.get(1)?.trim()
                if (heading != null) {
                    if (author != null) parts.add(Incoming(author, part.toString().trim()))
                    author = heading
                    part.clear()
                } else if (author != null) part.appendLine(line)
            }
            if (author != null) parts.add(Incoming(author, part.toString().trim()))
            if (parts.isNotEmpty()) parts.map { incomingMessage(it.sender, it.body.withoutRelay()) }.combined()
            else optJSONArray("messages").objectsForAgent().mapNotNull { it.text("from")?.let { sender -> Incoming(sender, "") } }
                .takeIf { it.isNotEmpty() }?.combined()?.copy(body = words, parts = emptyList())
        }
        else -> if (from != null && (from.startsWith("acp:") || from == "fromAgent")) incomingMessage(name ?: from, words) else null
    })?.copy(harness = text("fromHarness") ?: optJSONObject("claimed")?.text("fromHarness"))
}

private fun JSONObject.agentFile(): String? {
    val uri = text("uri")?.let { runCatching { URI(it) }.getOrNull() } ?: return null
    if (uri.scheme != "file" || uri.rawAuthority != null || uri.query != null || uri.fragment != null) return null
    return uri.path?.takeIf { it.startsWith('/') && '\u0000' !in it }
}

/** Ordered non-compact acpmux events. The link owns sequencing, replay and reconnect. */
internal class AgentRecords {
    private val byId = linkedMapOf<String, AgentRow>()
    private var activeTurn: String? = null
    private var anonymousMessage: String? = null
    private var sequence = 0L
    private var running = false
    private var startedAt: Long? = null
    private var lastAnswer: String? = null
    private var lastTool: String? = null
    var elevation: AgentElevation? = null
        private set
    var commands = emptyMap<String, String>()
        private set
    var title: String? = null
        private set
    var contextUsage: String? = null
        private set
    private val pending = mutableSetOf<String>()
    private val outputs = mutableMapOf<String, ToolOutput>()
    private val spawnTools = mutableSetOf<String>()
    private val children = mutableMapOf<String, AgentRecords>()
    private val parents = mutableMapOf<String, String>()
    private var background: BackgroundTurn? = null
    val rows: List<AgentRow> get() {
        val task = background ?: return byId.values.toList()
        if (task.held.isEmpty()) return byId.values.toList()
        val folded = task.folded(task.held.mapNotNull(byId::get))
        return byId.values.mapNotNull {
            when (it.id) {
                folded.id -> folded
                in task.held -> null
                else -> it
            }
        }
    }
    val busy: Boolean get() = running || pending.isNotEmpty() || elevation != null

    fun setStatus(status: String) {
        running = status == "running" || status == "waiting"
        if (status == "idle") elevation = null
    }

    fun append(record: JSONObject) {
        val msg = record.optJSONObject("msg") ?: return
        val kind = record.text("kind")
        sequence++
        val key = "event:${record.optLong("seq", sequence)}"
        when (record.text("dir")) {
            "mux" -> mux(kind, key, msg, (record.opt("at") as? Number)?.toLong())
            "in" -> if (kind == "claude.system.api_retry") notice(key, "Retrying…") else update(key, msg)
        }
    }

    private fun putItem(row: AgentRow) {
        byId[row.id] = row
        val task = background ?: return
        if (row.turnId == task.line.turnId) task.held.add(row.id)
    }

    private fun endBackground(status: String?) {
        val task = background ?: return
        background = null
        if (status == "failed" || status == "cancelled") return
        val held = task.held.mapNotNull(byId::get)
        if (task.quiet(held)) {
            task.held.forEach { byId.remove(it) }
            byId[task.line.id] = task.folded(held)
        }
    }

    private fun notice(key: String, text: String) {
        byId[key] = AgentRow(key, AgentRowKind.NOTICE, text)
    }

    private fun mux(kind: String?, key: String, msg: JSONObject, at: Long?) {
        when (kind) {
            "user_message" -> {
                val turn = msg.text("turnId") ?: return
                val prompt = msg.text("promptId") ?: turn
                if (!msg.optBoolean("steer")) activeTurn = turn
                anonymousMessage = null
                val provenance = msg.optJSONObject("_meta")?.optJSONObject("provenance")
                val task = msg.backgroundTurn(turn, prompt, provenance)
                if (task != null) {
                    background = task
                    byId[task.line.id] = task.line
                    return
                }
                val words = msg.text("text").orEmpty()
                val incoming = provenance?.incoming(words)?.copy(edited = provenance.has("editedBy"))
                if (incoming == null || background?.line?.turnId != turn) background = null
                if (incoming != null && incoming.sender.isEmpty() && incoming.body.isEmpty()) return
                val id = "prompt:$prompt"
                val parts = msg.optJSONArray("inlineParts").objectsForAgent().filter {
                    it.text("kind") == "file" || it.text("type") == "resource_link"
                }
                val files = parts.mapNotNull { it.agentFile() }
                byId[id] = AgentRow(
                    id, AgentRowKind.PROMPT, incoming?.body ?: words, sender = incoming?.sender,
                    senderHarness = incoming?.harness,
                    promptId = prompt, attachments = files.map { it.substringAfterLast('/') },
                    recordedImages = msg.recordedPromptImages(),
                    attachmentPaths = files, turnId = turn, sentAt = at,
                    incomingParts = incoming?.parts.orEmpty(),
                    incomingUnverified = incoming?.unverified == true,
                    incomingEdited = incoming?.edited == true,
                    chief = incoming != null && provenance != null && provenance.text("from") != null &&
                        provenance.text("kind") in setOf("agent_message", "session_message") &&
                        chiefID.matches(provenance.text("fromChief").orEmpty()),
                )
            }
            "turn_started" -> {
                activeTurn = msg.text("turnId") ?: return
                if (background?.line?.turnId != activeTurn) background = null
                startedAt = at
                lastAnswer = null
                lastTool = null
                anonymousMessage = null
                running = true
            }
            "turn_result" -> {
                val turn = msg.text("turnId") ?: return
                if (activeTurn != null && turn != activeTurn) return
                val start = startedAt
                val answer = (lastAnswer?.let(byId::get) ?: lastTool?.let(byId::get))
                    ?.takeIf { it.turnId == turn }
                if (answer != null) {
                    val duration = if (at != null && start != null && at >= start) {
                        java.lang.String.format(java.util.Locale.ROOT, "%.1fs", (at - start) / 1000.0)
                    } else null
                    byId[answer.id] = answer.copy(duration = duration, turnCompleted = msg.text("status") == "completed")
                }
                endBackground(msg.text("status"))
                startedAt = null
                lastAnswer = null
                lastTool = null
                elevation = null
                running = false
                activeTurn = null
                anonymousMessage = null
                pending.forEach { id -> byId[id]?.let { byId[id] = it.copy(resolved = "Closed") } }
                pending.clear()
                when (msg.text("status")) {
                    "failed" -> byId[key] = AgentRow(key, AgentRowKind.FAILED,
                        agentFailureCopy(msg.text("errorText") ?: msg.text("error")), turnId = turn)
                    "cancelled" -> notice(key, "Stopped")
                }
            }
            "elevation_request" -> {
                elevation = AgentElevation.from(msg)
                if (elevation == null) notice(key, "Review this request on your Mac.")
            }
            "elevation_decision" -> if (elevation?.id == msg.text("secretId")) elevation = null
            "permission_request" -> {
                anonymousMessage = null
                val permission = msg.text("permissionId") ?: return
                val row = agentPermissionRow(permission, msg.optJSONObject("request") ?: return)
                if (byId[row.id]?.resolved != null) return
                byId[row.id] = row
                if (row.permissionId != null) pending.add(row.id) else pending.remove(row.id)
            }
            "permission_decision" -> {
                val id = "permission:${msg.text("permissionId") ?: return}"
                val row = byId[id] ?: return
                val outcome = msg.optJSONObject("outcome") ?: return
                val selected = outcome.text("optionId").takeIf { outcome.text("outcome") == "selected" }
                val resolution = when {
                    selected == null -> "Cancelled"
                    selected == row.rejectOptionId -> "Denied"
                    row.kind == AgentRowKind.QUESTION -> "Answered"
                    selected == row.allowOptionId -> "Allowed once"
                    selected == row.permissionOptions["allow_always"] -> "Allowed: Always allow"
                    selected == row.permissionOptions["reject_always"] -> "Denied"
                    else -> "Resolved"
                }
                byId[id] = row.copy(resolved = resolution)
                pending.remove(id)
            }
            "steer_withdrawn" -> byId.remove("prompt:${msg.text("promptId") ?: return}")
            "message_superseded" -> {
                val id = "message:${msg.text("oldMessageId") ?: return}"
                byId.remove(id)
                if (anonymousMessage == id) anonymousMessage = null
            }
            "turn_retrying" -> notice(key, "Retrying…")
            "host_notice" -> if (msg.text("source") != "resume") notice(key, msg.text("text") ?: return)
            "failover" -> notice(key, "Switched from ${msg.text("from") ?: return} to ${msg.text("to") ?: return}")
            "policy_unenforced" -> notice(key, "The agent could not enforce ${msg.text("policy") ?: return}.")
        }
    }

    /** Child IDs and their calls are scoped to their transcript. Metadata can precede the
     * spawning tool record or arrive after it. Either order should yield just one child row. */
    private fun changeChild(change: JSONObject) {
        val id = change.text("id") ?: return
        val new = id !in children
        if (new) {
            // Link only to an existing ancestor, so a later metadata rewrite cannot create a cycle.
            change.text("parent")?.takeIf { it in children }?.let { parents[id] = it }
            children[id] = AgentRecords()
        }
        val parent = parents[id]?.let(children::get) ?: this
        val key = "child:$id"
        val previous = parent.byId[key]
        val task = change.text("task") ?: change.text("prompt") ?: previous?.detail
        val state = change.text("state")?.takeIf { it in childStates } ?: previous?.resolved ?: "running"
        val row = AgentRow(
            key, AgentRowKind.SUBAGENT, change.text("name") ?: previous?.text ?: task ?: id,
            task.orEmpty(), resolved = state, childRows = previous?.childRows.orEmpty(),
            turnId = previous?.turnId ?: parent.activeTurn,
        )
        change.text("toolCallId")?.let {
            val call = "tool:$it"
            parent.spawnTools.add(call)
            parent.byId.remove(call)
            parent.outputs.remove(call)?.patchIds?.forEach { patch -> parent.byId.remove(patch) }
        }
        if (new) parent.anonymousMessage = null
        parent.putItem(row)
        parents[id]?.let { refreshChild(it) }
    }

    private fun refreshChild(owner: String) {
        var id = owner
        while (true) {
            val child = children[id] ?: return
            val parent = parents[id]?.let(children::get) ?: this
            val key = "child:$id"
            val row = parent.byId[key] ?: return
            parent.putItem(row.copy(childRows = child.rows))
            id = parents[id] ?: return
        }
    }

    private fun update(key: String, msg: JSONObject) {
        val params = msg.optJSONObject("params") ?: msg
        val mux = params.optJSONObject("_meta")?.optJSONObject("acpmux")
            ?: msg.optJSONObject("_meta")?.optJSONObject("acpmux")
        mux?.optJSONArray("subagents").objectsForAgent().forEach(::changeChild)
        val update = params.optJSONObject("update") ?: msg.optJSONObject("update") ?: return
        val owner = mux?.text("subagent")
        if (owner == null) {
            updateItem(key, update)
        } else {
            val child = children[owner] ?: return
            if (update.text("sessionUpdate") !in childEvents) return
            child.updateItem(key, update)
            refreshChild(owner)
        }
    }

    private fun updateItem(key: String, update: JSONObject) {
        val event = update.text("sessionUpdate")
        val content = update.optJSONObject("content")
        when (event) {
            "available_commands_update" -> {
                val offered = update.optJSONArray("availableCommands") ?: return
                commands = buildMap {
                    for (item in offered.objectsForAgent()) {
                        val name = item.text("name")?.removePrefix("/") ?: continue
                        if (name.isBlank() || name.any { it.isWhitespace() }) continue
                        put(name, item.text("description").orEmpty())
                    }
                }
            }
            "session_info_update" -> title = update.text("title")?.take(200)
            "usage_update" -> {
                val used = update.optLong("used", -1)
                val size = update.optLong("size", -1)
                if (used >= 0 && size > 0) contextUsage = "$used / $size tokens"
            }
            "agent_message_chunk" -> {
                val text = content?.opt("text") as? String ?: return
                if (text.isEmpty()) return
                val id = update.text("messageId")?.let { "message:$it" } ?: anonymousMessage ?: key
                anonymousMessage = id
                lastAnswer = id
                val previous = byId[id]
                putItem(AgentRow(id, AgentRowKind.RESPONSE, previous?.text.orEmpty() + text, turnId = previous?.turnId ?: activeTurn))
                running = true
            }
            "tool_call", "tool_call_update" -> {
                val id = "tool:${update.text("toolCallId") ?: return}"
                if (id in spawnTools) return
                val before = byId[id]
                val meta = update.optJSONObject("_meta")
                if (event == "tool_call") {
                    if (meta?.optJSONObject("acpmux")?.optBoolean("planTool") == true ||
                        meta?.optJSONObject("claude")?.text("tool") in hiddenTools ||
                        meta?.optJSONObject("codexAppServer")?.text("itemType") == "sleep" ||
                        update.text("name") == "write_todos"
                    ) return
                    anonymousMessage = null
                    outputs.put(id, ToolOutput())?.patchIds?.forEach { byId.remove(it) }
                } else if (before == null) return
                val row = if (event == "tool_call") AgentRow(
                    id, AgentRowKind.TOOL, update.text("title") ?: "Tool", turnId = activeTurn,
                    toolCallId = update.text("toolCallId"),
                ) else before ?: return
                val tool = outputs[id] ?: return
                val applied = tool.apply(update, row)
                putItem(applied)
                if (applied.turnId == activeTurn) lastTool = id
                if (applied.resolved == "failed") {
                    tool.patchIds.forEach { byId.remove(it) }
                    tool.patchIds.clear()
                    return
                }
                val blocks = update.optJSONArray("content") ?: return
                val replaced = tool.patchIds.toMutableSet()
                tool.patchIds.clear()
                val snippets = linkedMapOf<String, MutableList<AgentRow>>()
                for (change in blocks.objectsForAgent()) {
                    if (change.text("type") != "diff") continue
                    val path = change.text("path") ?: continue
                    val old = (change.opt("oldText") as? String).orEmpty()
                    val new = change.opt("newText") as? String ?: continue
                    val patch = agentPatch("$id:diff:$path", path, old, new)
                    if (patch != null) snippets.getOrPut(path) { mutableListOf() }.add(patch)
                }
                for (parts in snippets.values) {
                    val patch = agentEditedFile(parts)
                    tool.patchIds.add(patch.id)
                    replaced.remove(patch.id)
                    putItem(patch.copy(turnId = row.turnId))
                }
                replaced.forEach { byId.remove(it) }
            }
            "compaction" -> when (update.text("state")) {
                "started" -> notice(key, "Compacting conversation…")
                "completed" -> notice(key, "Compacted conversation")
                "failed" -> notice(key, "Compaction failed")
            }
        }
    }

    private companion object {
        val childStates = setOf("running", "completed", "failed", "cancelled", "disconnected")
        val childEvents = setOf("agent_message_chunk", "tool_call", "tool_call_update")
        val hiddenTools = setOf("TodoWrite", "TodoRead", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet")
    }
}

/** Strip common context around a single ACP replacement and retain a compact review snippet. */
internal fun agentPatch(id: String, path: String, old: String, new: String): AgentRow? {
    if (old == new) return null
    fun lines(value: String) = if (value.isEmpty()) emptyList() else value.removeSuffix("\n").lines()
    val before = lines(old)
    val after = lines(new)
    val count = minOf(before.size, after.size)
    var head = 0
    while (head < count && before[head] == after[head]) head++
    var tail = 0
    while (tail < count - head && before[before.lastIndex - tail] == after[after.lastIndex - tail]) tail++
    val removed = before.subList(head, before.size - tail)
    val inserted = after.subList(head, after.size - tail)
    if (removed.isEmpty() && inserted.isEmpty()) return null
    val patch = buildList {
        before.subList((head - 3).coerceAtLeast(0), head).forEach { add(" $it") }
        removed.forEach { add("-$it") }
        inserted.forEach { add("+$it") }
        before.subList(before.size - tail, before.size - tail + minOf(tail, 3)).forEach { add(" $it") }
    }
    return AgentRow(id, AgentRowKind.EDIT, path, patch.joinToString("\n"), inserted = inserted.size, removed = removed.size)
}

/** Error bodies are untrusted. Labels come from the app, never a raw endpoint or JSON payload. */
internal fun agentFailureCopy(message: String?): String {
    val reason = message.orEmpty().take(8192).lowercase()
    return when {
        "trust.pending" in reason || "trust.untrusted" in reason -> "This folder isn’t trusted for agents yet."
        "429" in reason || "rate limit" in reason || "capacity" in reason ->
            "The agent is at capacity. Try again in a moment or switch models."
        "401" in reason || "unauthorized" in reason || "authentication" in reason ->
            "Sign in to the agent on your Mac, then try again."
        "context length" in reason || "context window" in reason -> "The chat is too long. Compact it and try again."
        "timeout" in reason || "timed out" in reason || "unreachable" in reason ->
            "The agent couldn’t reach its server. Try again in a moment."
        else -> "The turn ended with an error."
    }
}
