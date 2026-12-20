package dev.cmux.android

import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlin.coroutines.coroutineContext
import org.json.JSONObject

/** Terminal-hosted Claude questions and approvals are carried by the daemon ledger.
 * The ledger text is an untrusted snapshot. It is converted into the same AgentRow model as
 * acpmux questions, while answer delivery re-reads and matches the snapshot immediately before
 * sending any key. */
internal fun feedTerminalAsk(entry: JSONObject, id: String): AgentRow? {
    val rowId = id.takeIf { it.isNotBlank() } ?: return null
    val question = entry.optJSONObject("question")
    if (question != null) {
        val harness = question.text("harness") ?: "claude"
        if (harness != "claude") return null
        val questions = terminalQuestions(question) ?: return null
        val prompt = questions.firstOrNull()?.prompt ?: return null
        return AgentRow(
            rowId,
            AgentRowKind.QUESTION,
            prompt,
            detail = entry.text("body") ?: entry.text("subtitle").orEmpty(),
            questions = questions,
            permissionId = rowId,
            questionHarness = harness,
            permissionFingerprint = agentRequestDigest(question) ?: return null,
        )
    }
    val approval = entry.optJSONObject("approval") ?: return null
    if (approval.text("harness") != "claude") return null
    val tool = approval.text("tool") ?: return null
    val command = approval.text("command")
    val target = approval.text("target")
    val description = approval.text("description")
    if (terminalApprovalSubject(command, target) == null) return null
    val detail = command ?: target ?: ""
    val text = buildString {
        append("**Wants to use** ").append(tool)
        if (target != null && command == null) append(": `").append(target.replace('`', '\'')).append('`')
        if (description != null) append("\n\n").append(description)
    }
    return AgentRow(
        rowId,
        AgentRowKind.PERMISSION,
        text,
        detail = detail,
        permissionId = rowId,
        questionHarness = "claude",
        permissionFingerprint = agentRequestDigest(approval) ?: return null,
    )
}

private fun terminalQuestions(question: JSONObject): List<AgentAsk>? {
    val source = question.optJSONArray("questions") ?: return null
    if (source.length() == 0) return null
    val result = ArrayList<AgentAsk>(source.length())
    for (qi in 0 until source.length()) {
        val item = source.optJSONObject(qi) ?: return null
        val prompt = item.text("question") ?: return null
        val header = item.text("header").orEmpty()
        val options = item.optJSONArray("options") ?: return null
        if (options.length() == 0 || options.length() >= 9) return null
        val choices = ArrayList<AgentChoice>(options.length())
        val labels = HashSet<String>()
        for (oi in 0 until options.length()) {
            val option = options.optJSONObject(oi) ?: return null
            val label = option.text("label") ?: return null
            if (!labels.add(label)) return null
            choices += AgentChoice("terminal-$qi-$oi", label, option.text("description").orEmpty())
        }
        result += AgentAsk(
            "terminal-question-$qi", header, prompt, choices,
            multiple = item.optBoolean("multiSelect", false), allowsOther = true,
        )
    }
    return result
}

private fun compactTerminal(text: String): String = text.trim().split(Regex("\\s+")).joinToString(" ")
private fun denseTerminal(text: String): String = text.filterNot { it == ' ' || it == '\t' || it == '\r' || it == '\n' }

internal fun terminalQuestionScreenShows(screen: String, row: AgentRow): Boolean {
    val item = row.questions.firstOrNull() ?: return false
    val shown = compactTerminal(screen)
    if (!shown.contains(compactTerminal(item.prompt.take(80)))) return false
    return item.choices.withIndex().all { (index, option) ->
        shown.contains("${index + 1}. ${compactTerminal(option.label)}")
    }
}

private fun terminalApprovalSubject(command: String?, target: String?): String? {
    if (!command.isNullOrBlank()) return denseTerminal(command).take(400).takeIf { it.isNotEmpty() }
    if (target.isNullOrBlank() || "://" in target) return null
    val name = target.substringAfterLast('/').takeIf { it.isNotBlank() && it != "/" } ?: return null
    return compactTerminal(name).takeIf { it.isNotEmpty() }
}

internal fun terminalApprovalScreenShows(screen: String, approval: JSONObject): Boolean {
    val command = approval.text("command")
    val target = approval.text("target")
    val subject = terminalApprovalSubject(command, target) ?: return false
    val lines = screen.split('\n')
    val ask = lines.indexOfLast { it.contains("Do you want to") }
    if (ask < 0) return false
    val top = lines.subList(0, ask).indexOfLast { line ->
        val trim = line.trim()
        trim.length >= 8 && trim.all { it == '\u2500' }
    }
    if (top < 0) return false
    val below = lines.subList(ask + 1, lines.size).map { it.trim() }.filter { it.isNotEmpty() }
    if (below.isEmpty() || !below.first().contains("1. Yes") || !below.last().startsWith("Esc to cancel")) return false
    return if (command != null) {
        denseTerminal(lines.subList(top + 1, ask).joinToString(" ")).contains(subject)
    } else compactTerminal(lines[ask]).contains(subject)
}

internal fun terminalApprovalOffersAlways(screen: String): Boolean {
    val lines = screen.split('\n')
    val ask = lines.indexOfLast { it.contains("Do you want to") }
    if (ask < 0) return false
    val below = lines.subList(ask + 1, lines.size).map { it.trim() }.filter { it.isNotEmpty() }
    val second = below.getOrNull(1)?.removePrefix("❯")?.trim() ?: return false
    if (!second.startsWith("2. ")) return false
    val words = second.removePrefix("2. ").trim().lowercase()
    if (!(words.startsWith("yes") || words.startsWith("allow") || words.startsWith("approve") ||
            words.startsWith("proceed") || words.startsWith("accept"))) return false
    return listOf("don't ask again", "do not ask again", "always", "allow all", "this session")
        .any(words::contains)
}

internal fun terminalApprovalKey(action: FeedAction, offersAlways: Boolean): String? = when (action) {
    FeedAction.ALLOW -> "1"
    FeedAction.ALWAYS_ALLOW -> "2".takeIf { offersAlways }
    FeedAction.DENY, FeedAction.DECLINE -> "\u001b"
    else -> null
}

/** Re-read the exact ledger row and screen on a single daemon connection, then type one key at a
 * time. A changed row, screen, Mac or connection causes a refusal before the first write. */
internal suspend fun LiveSession.answerTerminalAsk(post: FeedPost, input: FeedSubmission) {
    val refused = "The agent moved on. Open the terminal to answer."
    val mac = post.sourceMac
    val surface = post.tabId.toIntOrNull() ?: throw FeedRefusal(refused)
    if (!post.terminal || macId.value != mac || post.row.permissionId == null) throw FeedRefusal(refused)
    val expectedId = post.id.removePrefix("term-$mac-").takeIf { it.isNotBlank() } ?: throw FeedRefusal(refused)
    withDaemon(mac) { daemon ->
        val ledger = daemon.request("list-notifications", JSONObject().put("limit", 100))
        val rows = ledger.optJSONArray("notifications") ?: throw FeedRefusal(refused)
        val newest = feedLedger(rows).firstOrNull { it.optInt("surface", -1) == surface }
            ?: throw FeedRefusal(refused)
        if (feedNotificationId(newest) != expectedId) throw FeedRefusal(refused)
        val fresh = feedTerminalAsk(newest, post.id) ?: throw FeedRefusal(refused)
        if (post.row.permissionFingerprint == null || fresh != post.row) {
            throw FeedRefusal(refused)
        }
        val screenReply = daemon.request("read-screen", JSONObject().put("surface", surface))
        val screen = screenReply.text("text") ?: throw FeedRefusal(refused)
        val keys: List<String>
        when (input) {
            is FeedSubmission.Answers -> {
                if (fresh.kind != AgentRowKind.QUESTION || !terminalQuestionScreenShows(screen, fresh)) throw FeedRefusal(refused)
                keys = terminalQuestionKeys(fresh, input.values)
            }
            is FeedSubmission.Decision -> {
                if (!post.acceptsDecision(input.action)) throw FeedRefusal(refused)
                val valid = when (fresh.kind) {
                    AgentRowKind.QUESTION -> input.action == FeedAction.DECLINE && terminalQuestionScreenShows(screen, fresh)
                    AgentRowKind.PERMISSION -> newest.optJSONObject("approval")?.let {
                        terminalApprovalScreenShows(screen, it)
                    } ?: false
                    else -> false
                }
                if (!valid) throw FeedRefusal(refused)
                val key = terminalApprovalKey(input.action, terminalApprovalOffersAlways(screen)) ?: throw FeedRefusal(refused)
                keys = listOf(key)
            }
            is FeedSubmission.Reply -> throw FeedRefusal(refused)
        }
        for ((index, key) in keys.withIndex()) {
            if (index > 0) delay(300)
            coroutineContext.ensureActive()
            if (macId.value != mac) throw FeedRefusal(refused)
            daemon.request("send", JSONObject().put("surface", surface)
                .put("bytes", android.util.Base64.encodeToString(key.toByteArray(Charsets.UTF_8), android.util.Base64.NO_WRAP)))
        }
    }
}

internal fun terminalQuestionKeys(row: AgentRow, answers: Map<String, AgentAnswer>): List<String> {
    if (row.questionHarness != "claude" || answers.keys != row.questions.map { it.id }.toSet()) throw FeedRefusal("Answer every question first.")
    val keys = ArrayList<String>()
    for (item in row.questions) {
        val answer = answers[item.id] ?: throw FeedRefusal("Answer every question first.")
        val nums = answer.choices.map { choice ->
            val index = item.choices.indexOfFirst { it.id == choice }
            if (index < 0) throw FeedRefusal("That choice is no longer offered.")
            index + 1
        }.sorted()
        val other = answer.other.trim()
        if (other.any { it.isISOControl() } || (other.isNotEmpty() && !item.allowsOther)) throw FeedRefusal("That answer cannot be typed into the terminal.")
        val otherRow = item.choices.size + 1
        if (item.multiple) {
            if (nums.isEmpty() && other.isEmpty()) throw FeedRefusal("Answer every question first.")
            keys += nums.map(Int::toString)
            if (other.isNotEmpty()) {
                keys += otherRow.toString()
                keys += "\u001b[B".repeat(otherRow - 1)
                keys += other
                keys += "\u001b[B"
                keys += "\r"
            } else keys += "\t"
        } else {
            if (nums.size == 1 && other.isEmpty()) keys += nums.first().toString()
            else if (nums.isEmpty() && other.isNotEmpty()) keys += listOf(otherRow.toString(), other, "\r")
            else throw FeedRefusal("Answer every question first.")
        }
    }
    if (row.questions.size > 1 || row.questions.any { it.multiple }) keys += "1"
    return keys
}
