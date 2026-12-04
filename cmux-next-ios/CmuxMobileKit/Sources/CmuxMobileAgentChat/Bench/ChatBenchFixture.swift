// DEBUG and Demo builds only: the chat engines bench's fixtures (ChatEngineBenchUITests,
// ~/.cmux/ios-next/chat-engines/HARNESS.md). Mock content only: never a real model or a Mac.
#if DEBUG
import Foundation

/// The chat engines bench's settings, from the environment (`SIMCTL_CHILD_<NAME>` on a simulator).
/// With `CMUX_MOBILE_CHAT_BENCH=1` and the list rig's `CMUX_MOBILE_LIST_SCREEN=chat`, the mock agent
/// serves the bench's long paged transcript and streamed turn instead of its demo history, and the
/// bench recorder (``ChatBenchRecorder``) measures the chat.
/// - `CMUX_MOBILE_CHAT_BENCH_MESSAGES=N` (default 10000): messages in the whole transcript, four a
///   turn (a prompt, a read card, a command card and an answer).
/// - `CMUX_MOBILE_CHAT_BENCH_PAGE=N` (default 40): turns the chat opens with, and turns per older page.
/// - `CMUX_MOBILE_CHAT_BENCH_PAGE_MS=MS` (default 250): how long the Mac takes to read an older page.
/// - `CMUX_MOBILE_CHAT_BENCH_TPS=N` (default 40): the streamed answer's tokens a second (a token is
///   four characters, one chunk).
/// - `CMUX_MOBILE_CHAT_BENCH_OUT=PATH`: where the recorder writes its JSON result (on a simulator, a
///   path on the host the UI test reads).
/// - `CMUX_MOBILE_CHAT_BENCH_REF=SHA`: the commit measured, copied into the result.
public struct ChatBenchSettings: Sendable {
    public static let shared = ChatBenchSettings()

    public var enabled: Bool
    public var messages: Int
    public var pageTurns: Int
    public var pageDelayMs: Int
    public var pageDelay: Duration { .milliseconds(pageDelayMs) }
    public var tokensPerSecond: Double
    public var outputPath: String?
    public var ref: String?

    /// Turns in the whole transcript.
    public var turns: Int { max(1, messages / Self.messagesPerTurn) }
    /// A prompt, a read card, a command card and an answer.
    public static let messagesPerTurn = 4

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        enabled = environment["CMUX_MOBILE_CHAT_BENCH"] == "1"
        messages = environment["CMUX_MOBILE_CHAT_BENCH_MESSAGES"].flatMap(Int.init).map { max(4, $0) } ?? 10_000
        pageTurns = environment["CMUX_MOBILE_CHAT_BENCH_PAGE"].flatMap(Int.init).map { max(1, $0) } ?? 40
        pageDelayMs = environment["CMUX_MOBILE_CHAT_BENCH_PAGE_MS"].flatMap(Int.init).map { max(0, $0) } ?? 250
        tokensPerSecond = environment["CMUX_MOBILE_CHAT_BENCH_TPS"].flatMap(Double.init).map { max(1, $0) } ?? 40
        outputPath = environment["CMUX_MOBILE_CHAT_BENCH_OUT"]
        ref = environment["CMUX_MOBILE_CHAT_BENCH_REF"]
    }
}

/// The bench's transcript: deterministic agent work, oldest turn 0. Every tenth turn from 3 answers
/// with a long code block, from 7 with a markdown-heavy message, from 5 with the list rig's code and
/// table answer; the rest answer in a few sentences of varied length.
@MainActor
enum ChatBenchFixture {
    /// The list rig's chat tab (`ListStressRig`, screen `chat`): only it gets the bench transcript, so
    /// the neighbour chats the tab pager keeps loaded stay small and every engine pays the same.
    nonisolated static let benchTabID = "t-codex-stress"

    nonisolated static func isBenchChat(_ sessionID: String) -> Bool { sessionID.hasPrefix(benchTabID) }

    /// The prompt the recorder sends for the streamed turn.
    static let streamPrompt = "Walk me through the dialer change, with the code"

    /// When turn 0 started: each turn is 30 s after the one before, the newest a minute ago.
    static let base = Date().addingTimeInterval(-Double(ChatBenchSettings.shared.turns) * 30 - 60)

    /// The events of turns `range`, oldest first.
    static func turns(_ range: Range<Int>) -> [AgentSessionEvent] {
        range.flatMap { turn($0) }
    }

    static func turn(_ index: Int) -> [AgentSessionEvent] {
        let id = "bench-\(index)"
        let at = base.addingTimeInterval(Double(index) * 30)
        let file = files[index % files.count]
        let suite = "\(file.split(separator: "/").last?.split(separator: ".").first ?? "Link")Tests"
        return [
            .userMessage(text: prompt(index), promptId: "p-\(id)", turnId: id, attachments: [], at: at),
            .turnStarted(turnId: id, at: at),
            .update(.toolCall(ACPToolCall(
                id: "\(id)-read", title: "Read \(file)", kind: .read, status: .completed,
                content: [.content(.text(MockStressContent.code(lines: 10, seed: index)))],
                locations: [.init(path: file)]
            ))),
            .update(.toolCall(ACPToolCall(
                id: "\(id)-run", title: "swift test --filter \(suite)", kind: .execute, status: .completed,
                content: [.content(.text(MockStressContent.testOutput(index)))],
                rawInput: .object(["command": .string("swift test --filter \(suite)")])
            ))),
            .update(.agentMessageChunk(text: answer(index), messageId: "\(id)-m")),
            .turnResult(turnId: id, status: .completed, errorText: nil, at: at.addingTimeInterval(20)),
        ]
    }

    private static let files = [
        "CmuxMobileTransport/LinkDialer.swift", "CmuxMobileTransport/FrameCodec.swift",
        "CmuxMobileAgentChat/AgentChatStore.swift", "rust/cmux-mobile-link/src/relay.rs",
        "CmuxMobileShell/ShellModel.swift",
    ]

    static func prompt(_ index: Int) -> String {
        [
            "Make the dialer retry with backoff (#\(index))",
            "Why does the relay drop frames on cellular?",
            "Add tests for the transport switch, and keep them under a second each",
            "Summarize what changed since yesterday",
            "The reconnect banner flickers when the Mac sleeps. Can you find out why and fix it without touching the relay?",
        ][index % 5]
    }

    static func answer(_ index: Int) -> String {
        switch index % 10 {
        case 3: return longCode(index)
        case 5: return MockStressContent.answer(index)
        case 7: return markdownHeavy(index)
        default: return shortAnswer(index)
        }
    }

    static func shortAnswer(_ index: Int) -> String {
        let sentences = [
            "Done: the dialer keeps one attempt in flight per Mac, and a failed attempt waits before the next one.",
            "The relay drops a frame when its 9-byte header is split across two reads; the codec now buffers until the header is whole.",
            "All 24 link tests pass, and the new retry cap test runs in 40 ms.",
            "I left the relay untouched. The flicker came from the banner reading the link state twice in one frame.",
            "Nothing else changed in the transport since yesterday's merge.",
        ]
        let count = 1 + index % 3
        return (0..<count).map { sentences[(index + $0) % sentences.count] }.joined(separator: " ")
    }

    /// An answer that is mostly one long fenced code block (80 lines).
    static func longCode(_ index: Int) -> String {
        let block = dialerLines(80)
        return "Here is the whole dialer after the change (#\(index)):\n\n```swift\n" + block
            + "\n```\n\nThe cap keeps a phone that lost its Mac from dialing more than twice a minute."
    }

    static func dialerLines(_ count: Int) -> String {
        var lines: [String] = []
        for line in 0..<count {
            switch line % 8 {
            case 0: lines.append("func attempt\(line)(mac: MacID, attempt: Int) async throws -> Link {")
            case 1: lines.append("    let delay = retryDelay(attempt: attempt) // capped at 30 s")
            case 2: lines.append("    try await Task.sleep(for: delay)")
            case 3: lines.append("    guard !Task.isCancelled else { throw CancellationError() }")
            case 4: lines.append("    let frame = try FrameCodec.header(kind: .hello, channel: \(line % 9), length: 9)")
            case 5: lines.append("    log.debug(\"dial \\(mac) attempt \\(attempt) after \\(delay)\")")
            case 6: lines.append("    return try await transport.connect(mac, first: frame)")
            default: lines.append("}")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// A markdown-heavy message: headings, nested and numbered lists, a task list, a quote, a table,
    /// inline code, links, bold and italics.
    static func markdownHeavy(_ index: Int) -> String {
        """
        ## What changed (#\(index))

        The **dialer** now retries with *exponential backoff*, and the relay keeps `FrameCodec` whole across reads.

        ### Transport
        1. `LinkDialer.connect(mac:timeout:)` waits `retryDelay(attempt:)` before each try:
           - 1 s, 2 s, 4 s, then **30 s** at most
           - a new network path resets the count
        2. The relay buffers a split header instead of dropping the frame.

        ### Checks
        - [x] 24 link tests pass
        - [x] `testRetryCap` added
        - [ ] Cellular soak on a real phone

        > A phone that lost its Mac dials at most twice a minute, so the Mac's log stays readable.

        | Case | Before | After |
        | --- | --- | --- |
        | Wi-Fi drop | gave up | retries 1, 2, 4 s |
        | Cellular handoff | one try | retries until linked |
        | Mac asleep | banner flickered | steady "Reconnecting" |

        See [the transport notes](https://example.com/transport) and `verify/link-retry.md` for the soak plan.
        """
    }

    /// What the bench types into the composer (`composerGrow`): wraps to four lines on an iPhone 16e.
    static let composerText = "The dialer should retry with backoff, capped at thirty seconds, and a new network path resets the count so a phone back on Wi-Fi links at once"

    // MARK: The streamed turn

    /// One step of the streamed turn.
    enum Step {
        /// Text streamed in four-character chunks (one token each) as message `segment`.
        case text(String, segment: Int)
        case toolOpens(ACPToolCall)
        case toolCloses(ACPToolCallUpdate)
        case pause(Duration)
    }

    /// About 20 s at 40 tokens a second: markdown, a read card that opens and closes, a command card
    /// that runs 1.5 s, a long code block, an edit card with a diff, and a closing table.
    static func streamSteps(turn: String) -> [Step] {
        let read = "\(turn)-bench-read"
        let run = "\(turn)-bench-run"
        let edit = "\(turn)-bench-edit"
        return [
            .text("""
            ## The dialer change

            I'll read the dialer first, then run the link tests. The **short version**: each Mac gets one \
            attempt in flight, and a failed attempt waits `retryDelay(attempt:)` before the next.

            """, segment: 0),
            .toolOpens(ACPToolCall(id: read, title: "Read LinkDialer.swift", kind: .read, status: .inProgress,
                                   locations: [.init(path: "CmuxMobileTransport/LinkDialer.swift")])),
            .pause(.milliseconds(800)),
            .toolCloses(ACPToolCallUpdate(toolCallId: read, status: .completed,
                                          content: [.content(.text(MockStressContent.code(lines: 12, seed: 3)))])),
            .text("""
            The dialer schedules one timer per Mac. Running the tests before I change anything:

            """, segment: 1),
            .toolOpens(ACPToolCall(id: run, title: "swift test --filter LinkDialerTests", kind: .execute, status: .inProgress,
                                   rawInput: .object(["command": .string("swift test --filter LinkDialerTests")]))),
            .pause(.milliseconds(1500)),
            .toolCloses(ACPToolCallUpdate(toolCallId: run, status: .completed,
                                          content: [.content(.text(MockStressContent.testOutput(1)))])),
            .text("All 24 pass. Here is the retry loop:\n\n```swift\n" + retryLoopLines(36) + "\n```\n\n", segment: 2),
            .toolOpens(ACPToolCall(id: edit, title: "Edit LinkDialer.swift", kind: .edit, status: .inProgress,
                                   content: [.diff(path: "CmuxMobileTransport/LinkDialer.swift",
                                                   oldText: MockStressContent.code(lines: 14, seed: 5),
                                                   newText: MockStressContent.code(lines: 14, seed: 5, edited: true))])),
            .pause(.milliseconds(600)),
            .toolCloses(ACPToolCallUpdate(toolCallId: edit, status: .completed)),
            .text("""
            | Case | Before | After |
            | --- | --- | --- |
            | Wi-Fi drop | gave up | retries 1, 2, 4 s |
            | Cellular | one try | retries until linked |

            - The cap is **30 s**
            - A new network path resets the count
            """, segment: 3),
        ]
    }

    static func retryLoopLines(_ count: Int) -> String {
        var lines: [String] = []
        for line in 0..<count {
            switch line % 6 {
            case 0: lines.append("func dial\(line)(_ mac: MacID) async throws -> Link {")
            case 1: lines.append("    for attempt in 0..<maxAttempts {")
            case 2: lines.append("        if let link = try? await connect(mac) { return link }")
            case 3: lines.append("        try await Task.sleep(for: retryDelay(attempt: attempt))")
            case 4: lines.append("    }")
            default: lines.append("}")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Older pages

    /// Older pages wait for the recorder while it holds them (the load-older phase: a page lands
    /// while the reader is still, at a moment the UI test picks).
    static var holdsPages = false {
        didSet { if !holdsPages { while releaseHeld() {} } }
    }
    private static var held: [@MainActor () -> Void] = []
    /// Pages asked for, and pages delivered (the recorder's state line).
    private(set) static var pagesRequested = 0
    private(set) static var pagesDelivered = 0
    static var pagesHeld: Int { held.count }

    /// A source asked for a page: `deliver` sends it after the Mac's read time, or when released.
    static func request(after delay: Duration, _ deliver: @escaping @MainActor () -> Void) {
        pagesRequested += 1
        if holdsPages {
            held.append(deliver)
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            deliver()
            pagesDelivered += 1
        }
    }

    /// Delivers the oldest held page now; false when none waits.
    @discardableResult
    static func releaseHeld() -> Bool {
        guard !held.isEmpty else { return false }
        let deliver = held.removeFirst()
        deliver()
        pagesDelivered += 1
        return true
    }
}
#endif
