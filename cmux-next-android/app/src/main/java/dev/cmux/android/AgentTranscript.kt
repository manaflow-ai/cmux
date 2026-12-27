package dev.cmux.android

import java.text.Normalizer
import org.json.JSONObject

/** UI projection of a session. Transport sequence, replay and idempotency belong to the link. */
internal enum class AgentRowKind { PROMPT, RESPONSE, TOOL, NOTICE, EDIT, QUESTION, PERMISSION, FAILED, SUBAGENT }

internal data class AgentRow(
    val id: String,
    val kind: AgentRowKind,
    val text: String,
    val detail: String = "",
    val questions: List<AgentAsk> = emptyList(),
    val duration: String? = null,
    val attachments: List<String> = emptyList(),
    val resolved: String? = null,
    val replyingTo: String? = null,
    val inserted: Int = 0,
    val removed: Int = 0,
    val promptId: String? = null,
    val permissionId: String? = null,
    val questionHarness: String? = null,
    val allowOptionId: String? = null,
    val rejectOptionId: String? = null,
    val permissionFingerprint: String? = null,
    val attachmentPaths: List<String> = emptyList(),
    val turnId: String? = null,
    val sender: String? = null,
    /** Harness family supplied by acpmux provenance for incoming agent messages. */
    val senderHarness: String? = null,
    val toolImages: List<AgentToolImage> = emptyList(),
    val toolCommand: String? = null,
    val childRows: List<AgentRow> = emptyList(),
    val chief: Boolean = false,
    val incomingParts: List<Pair<String, String>> = emptyList(),
    val incomingUnverified: Boolean = false,
    val incomingEdited: Boolean = false,
    val sentAt: Long? = null,
    val promptImage: AgentToolImage? = null,
    val recordedImages: List<AgentRecordedImage> = emptyList(),
    // Recognized ACP permission kinds in display order, each bound to a unique option ID.
    val permissionOptions: Map<String, String> = emptyMap(),
    val toolCallId: String? = null,
    val outputCut: AgentToolOutputCut? = null,
    // A completed answer can lack timestamps in a joined or paged event stream.
    val turnCompleted: Boolean = false,
)

internal data class AgentAsk(
    val id: String,
    val header: String,
    val prompt: String,
    val choices: List<AgentChoice>,
    val multiple: Boolean = false,
    val allowsOther: Boolean = true,
)

internal data class AgentChoice(val id: String, val label: String, val detail: String = "")

internal data class AgentAnswer(val choices: Set<String> = emptySet(), val other: String = "") {
    fun toggle(item: AgentAsk, choice: String): AgentAnswer {
        if (item.choices.none { it.id == choice }) return this
        if (!item.multiple) return AgentAnswer(setOf(choice))
        return copy(choices = if (choice in choices) choices - choice else choices + choice)
    }

    fun custom(item: AgentAsk, value: String): AgentAnswer {
        if (!item.allowsOther) return this
        return copy(choices = if (item.multiple || value.isBlank()) choices else emptySet(), other = value)
    }

    fun labels(item: AgentAsk): List<String> {
        val labels = item.choices.filter { it.id in choices }.map { it.label }
        return if (other.isNotBlank() && item.allowsOther) labels + other.trim() else labels
    }
}

internal fun List<AgentAsk>.nextUnanswered(current: Int, answers: Map<String, AgentAnswer>): Int? {
    if (isEmpty()) return null
    return (1..size).map { (current + it) % size }
        .firstOrNull { answers[get(it).id]?.labels(get(it)).isNullOrEmpty() }
}

internal data class AgentHit(val row: String, val fraction: Float)

private val combiningMarks = Regex("\\p{M}+")
private fun String.forAgentSearch() = Normalizer.normalize(this, Normalizer.Form.NFD)
    .replace(combiningMarks, "").lowercase()

/** The iOS search skips folded tools and thoughts and counts non-overlapping matches. */
internal fun agentHits(rows: List<AgentRow>, query: String): List<AgentHit> {
    val needle = query.trim().forAgentSearch()
    if (needle.isEmpty()) return emptyList()
    return buildList {
        for (row in rows) {
            if (row.kind != AgentRowKind.PROMPT && row.kind != AgentRowKind.RESPONSE) continue
            val haystack = row.text.forAgentSearch()
            var index = haystack.indexOf(needle)
            while (index >= 0) {
                add(AgentHit(row.id, index.toFloat() / haystack.length))
                index = haystack.indexOf(needle, index + needle.length)
            }
        }
    }
}

/** Data used by the explicitly selected offline demo, from CmuxMobileAgentChat/MockScript.swift. */
internal object AgentExamples {
    val questions = listOf(
        AgentAsk(
            "default", "Cellular", "Which transport should be the default on cellular?",
            listOf(
                AgentChoice("webrtc", "WebRTC", "Fastest to connect; uses TURN when there's no direct path."),
                AgentChoice("wireguard", "Built-in", "One connection for every service; falls back to the relay."),
            ),
        ),
        AgentAsk(
            "surfaces", "Settings", "Where should the switch appear?",
            listOf(
                AgentChoice("connection", "Settings → Connection"),
                AgentChoice("per-mac", "Per Mac", "Long-press a Mac in the sidebar."),
                AgentChoice("debug", "Debug menu only"),
            ),
            multiple = true,
        ),
    )

    val intro = AgentRow("intro", AgentRowKind.PROMPT, "Refactor transport layer")
    val question = AgentRow(
        "question", AgentRowKind.QUESTION, "Which transport should be the default on cellular?",
        questions = questions,
    )
    val permission = AgentRow(
        "permission", AgentRowKind.PERMISSION, "Run the Rust tests?",
        "cargo test -p cmux-mobile-link",
    )

    val history = listOf(
        AgentRow("frame", AgentRowKind.PROMPT, "Walk me through the frame format."),
        AgentRow(
            "frame-explanation", AgentRowKind.RESPONSE,
            """Every link frame is a fixed 9-byte header followed by the payload:

```rust
pub struct Frame {
    len: u32,
    channel: u32,
    kind: FrameKind,
    payload: Bytes,
}
```

| Type | Meaning | Payload |
| --- | --- | --- |
| 0 | open a channel | service, args |
| 1 | data | raw bytes |
| 2 | close a channel | code, reason |

The transport underneath never sees channels, so **WebRTC and WireGuard can share it unchanged**.""",
            duration = "18.0s",
        ),
        AgentRow("report", AgentRowKind.PROMPT, "Compare the two transports."),
        AgentRow(
            "report-answer", AgentRowKind.RESPONSE,
            """| Area | Result |
| --- | --- |
| WebRTC | First LAN attempt can time out once (8 s ICE), retry succeeds |
| Built-in | Handshake retries bounded, relay adds a round trip |
| Tests | 14 suites, all green |

The full write-up is in the report. The device build runs in the xcodebuild tab.""",
        ),
        AgentRow(
            "report-file", AgentRowKind.EDIT, "transport-report.html",
            "+ <h1>Transport comparison</h1>\n+ <p>Direct LAN and relay results</p>",
            duration = "41.0s", inserted = 29,
        ),
    )

    val tools = listOf(
        "Read LinkDialer.swift" to "public func dial(_ mac: MacDevice) async throws -> MacLink",
        "Search for TransportKind" to "Sources/CmuxMobileTransport/TransportKind.swift",
        "Edit LinkDialer.swift" to "- return try await dial(mac)\n+ return try await dial(mac, transport: preferred)",
        "Write transport-report.html" to "Added a transport comparison table.",
        "Run swift test" to "Test Suite 'LinkDialerTests' passed.\nExecuted 3 tests, with 0 failures.",
        "Web search" to "Connection establishment and retry timing",
        "Task" to "Check the alternative transport on cellular.",
        "To-do list" to "✓ Read the dialer\n✓ Compare transports\n○ Wire Settings",
        "MCP" to "The tool could not reach its server.",
    ).mapIndexed { index, (label, output) ->
        AgentRow("tool-$index", AgentRowKind.TOOL, label, output)
    }

    // MockAgentSession+Parity.replayAgentMessageTurns, projected by the same code as a live replay.
    private fun incomingHistory(): List<AgentRow> {
        val records = AgentRecords()
        val start = System.currentTimeMillis() - 2_700_000L
        fun label(id: String, from: String, text: String) =
            "[message $id from $from (an agent, not Leo), relayed by the lane-gh broker; " +
                "its text ends at \"[end of message $id]\"]\n$text\n[end of message $id]"
        fun replay(index: Int, text: String, provenance: JSONObject, answer: String) {
            val turn = "history-agent-$index"
            val at = start + 120_000L * index
            fun mux(kind: String, msg: JSONObject, time: Long = at) {
                records.append(JSONObject().put("dir", "mux").put("at", time).put("kind", kind)
                    .put("msg", msg.put("turnId", turn)))
            }
            mux("user_message", JSONObject().put("promptId", "p-$turn").put("text", text)
                .put("_meta", JSONObject().put("provenance", provenance)))
            mux("turn_started", JSONObject())
            val update = JSONObject().put("sessionUpdate", "agent_message_chunk").put("messageId", "$turn-m")
                .put("content", JSONObject().put("type", "text").put("text", answer))
            records.append(JSONObject().put("dir", "in")
                .put("msg", JSONObject().put("params", JSONObject().put("update", update))))
            mux("turn_result", JSONObject().put("status", "completed"), at + 8_000L)
        }
        replay(
            0, label("4f4d68ff", "build-box/lane-3",
                "**#36125 is green** at `64d6b1b`; the exact-head review is a SHIP.\n\n" +
                    "- the send relay lists other machines' sessions\n- the audit names sender and target, never the text"),
            JSONObject().put("kind", "agent_message").put("from", "fromAgent").put("fromName", "build-box/lane-3"),
            "Noted: #36125 lands once its base-only reds are confirmed.",
        )
        replay(
            1, """3 messages from other agents arrived while you were busy. Each follows as it was sent, oldest first.

[agent message 1 of 3] from build-box/lane-3

${label("a1b2c3d4", "build-box/lane-3", "Rebased on `feat-cmux-next`; CI is running.")}

[agent message 2 of 3] from coordinator

Take the iOS half next; the parser is shared.

[agent message 3 of 3] from studio-mac/codex-1

${label("9e8f7a6b", "studio-mac/codex-1", "**Review:** SHIP at `64d6b1b`.")}""",
            JSONObject().put("kind", "agent_digest"),
            "Taking the iOS half; the review's SHIP is at the head.",
        )
        replay(
            2, "Please rebase **#36125** on `feat-cmux-next` and post the exact-head build.",
            JSONObject().put("kind", "session_message").put("from", "optchat-home-12")
                .put("fromName", "Chief").put("fromChief", "agent_mux"),
            "Rebasing now; I'll post the build when it is green.",
        )
        // MockScript.attachmentPNG: 240×160 indigo, three white rounded rectangles at 90% opacity.
        val photo = AgentToolImage(
            "iVBORw0KGgoAAAANSUhEUgAAAPAAAACgAQMAAAAIFXMmAAAABlBMVEVYVtbu7vu4OOcnAAAAU0lE" +
            "QVR42u3UsQkAIAxEUTvHcBRHc1XHsBAjpBSOCJb+3742uZSIviibqDsXxcO5Kp7OTfG6YZPB8Mlv" +
            "txYccvAGwRMRu8auwewasWswzK4RfdsGkxBpX+o/J+4AAAAASUVORK5CYII=",
            "image/png",
        )
        return records.rows + AgentRow(
            "prompt:p-h2", AgentRowKind.PROMPT,
            "Audit the transport switch: check both dialers in parallel and write a report with a screenshot",
            promptId = "p-h2", turnId = "history-2",
            attachments = listOf("connection-settings.png"), promptImage = photo,
        )
    }

    fun rows(scene: String) = when (scene) {
        "agent-empty", "agent-new", "agent-loading", "agent-picker" -> emptyList()
        "agent-permission" -> history + intro + permission
        "agent-error" -> history + intro + AgentRow("error", AgentRowKind.FAILED, "Message wasn't sent.")
        "agent-streaming" -> history + intro
        "agent-tools" -> listOf(intro) + tools
        "agent-subagent" -> history + intro + AgentRow(
            "subagent", AgentRowKind.SUBAGENT, "Review the dialer", "Compare transports on cellular.",
            resolved = "completed", childRows = listOf(tools.first(), tools[1],
                AgentRow("child-final", AgentRowKind.RESPONSE, "Two attempts completed. No new failures.")),
        )
        "agent-incoming" -> incomingHistory()
        "agent-links" -> listOf(AgentRow(
            "links", AgentRowKind.RESPONSE,
            "[Open web](https://example.com)\n\n[Open ghostty](cmux://session/ghostty-agent)\n\n[Read report](transport-report.html)",
        ))
        "agent-scroll" -> listOf(AgentRow(
            "scroll", AgentRowKind.RESPONSE,
            "```sh\n" + "echo yes ".repeat(24) + "\n```\n\nA|B|C|D|E|F|G\n---|---|---|---|---|---|---\n1|2|3|4|5|6|7",
        ))
        "agent-markdown", "agent-offline" -> history
        "agent-long" -> (1..80).flatMap { n -> history.map { it.copy(id = "$n-${it.id}") } }
        else -> history + intro +
            AgentRow("ask-text", AgentRowKind.RESPONSE, "Both test suites pass. Two product decisions before I wire Settings:") +
            question
    }
}
