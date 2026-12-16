package dev.cmux.android

import java.text.Normalizer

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
    val toolImages: List<AgentToolImage> = emptyList(),
    val toolCommand: String? = null,
    val childRows: List<AgentRow> = emptyList(),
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
        "agent-incoming" -> listOf(AgentRow(
            "incoming", AgentRowKind.RESPONSE, "Please check the report.", sender = "Chief",
        ))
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
