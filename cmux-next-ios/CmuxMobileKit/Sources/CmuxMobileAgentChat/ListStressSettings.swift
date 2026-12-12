// DEBUG and Demo builds only: the list scroll stress rig (verify/listperf/).
#if DEBUG
import Foundation

/// Launch settings for the list scroll rig, from the environment
/// (`SIMCTL_CHILD_<NAME>` on a simulator). The rig itself lives in CmuxMobileShell
/// (`ListStressRig`); the mock agent reads the two chat settings here.
/// - `CMUX_MOBILE_LIST_SCREEN`: the list to measure: `workspaces`, `tabs`, `chat`, `diff`,
///   `artifacts` (the chat's Files and Artifacts grid; each replayed turn names an image, a page and a PDF), `home`, or `feed`
///   (seeded by `CMUX_MOBILE_FEED_STRESS`, as a reference for the rebuilt Feed), or `terminals`
///   (`LIST_COUNT` terminal tabs opened, then hidden but warm behind the workspaces list; with
///   `CMUX_MOBILE_LIST_TERMINAL_VISIBLE=1` the first one stays on screen instead).
/// - `CMUX_MOBILE_LIST_COUNT=N`: rows to seed (workspaces, tabs) or replayed turns (chat, diff).
/// - `CMUX_MOBILE_LIST_LIVE_HZ=HZ`: live changes per second while scrolling (workspace activity).
/// - `CMUX_MOBILE_LIST_STREAM=1`: every prompt streams one long answer with no waits (`terminals`:
///   every mock shell streams a row every 20 ms).
/// - `CMUX_MOBILE_LIST_SEND=1` (chat): type and send a prompt through the composer after the chat
///   opens (the mock's own turn, or the long answer with `LIST_STREAM=1`), as a person does.
/// - `CMUX_MOBILE_LIST_HOLD_TURN=1` (chat, with `LIST_SEND=1`): the sent prompt's turn stays running
///   with no output until stopped, so its working row and elapsed time stay live (a running chat).
///   Each redraw of a working row's elapsed time then logs `FRAMELOG list-stress label-tick`.
/// - `CMUX_MOBILE_LIST_LEAVE_NEWEST=0` (chat): stay at the newest turn after the send (by default the
///   rig scrolls to the top, as a reader who left it).
/// - `CMUX_MOBILE_LIST_PASSES=N`: top to bottom and back N times at `CMUX_MOBILE_LIST_SPEED` pt/s
///   (default 2400), one frame-interval window per direction (needs `CMUX_MOBILE_FRAMELOG=1`).
/// - `CMUX_MOBILE_LIST_PAN=1`: pan sideways instead (the diff's unwrapped code), one window per
///   direction (`<screen>-right-N`, `<screen>-left-N`).
/// - `CMUX_MOBILE_LIST_WRAP=1`, `CMUX_MOBILE_LIST_SPLIT=1`: the diff screen wraps lines, or shows Split
///   (where the width allows it: an iPad). `CMUX_MOBILE_LIST_HOLD_X=PT` with `LIST_PASSES=0`: pans the
///   widest scroll view to PT and holds (screenshots of the pinned gutter).
/// - `CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1`: exit after the last pass (the rig waits for the exit).
/// - `CMUX_MOBILE_LIST_REFRESH_SECONDS=S` (workspaces): the list gets a pull to refresh that takes S
///   seconds (mock mode has no live refresh), for the pull-to-refresh rig (verify/pull-to-refresh.md).
/// - `CMUX_MOBILE_LIST_PULL_TRACE=1` (with `LIST_PASSES=0`): log one `PULL` line per frame that changes:
///   the list's offset and top inset, the refresh wheel's and the search field's frames in the window.
/// - `CMUX_MOBILE_LIST_READER_WATCH=1` (with `LIST_PASSES=0`): every display frame the person does not
///   move the list, whether the row being read moved, as an invisible element "list.reader.watch"
///   (`ListReaderWatch`; WorkspacesStressUITests reads it).
/// - `CMUX_MOBILE_LIST_FLOOD=N` (workspaces, feed): a busy Mac through the real live path (`LiveFloodRig`):
///   N working agents whose titles change `CMUX_MOBILE_LIST_FLOOD_TITLE_HZ` times a second each (default 3),
///   a new workspace every `CMUX_MOBILE_LIST_FLOOD_ADD_SECONDS` (default 2) and a notification (a Feed item)
///   every 0.5 s, from an in-process fake daemon through `WorkspaceSync`, `AppStore`, `TerminalFeed` and
///   `FeedStore`, while the rig scrolls. `CMUX_MOBILE_LIST_FLOOD_ROWS=M`: M workspaces at the start (the
///   rest idle); `CMUX_MOBILE_LIST_FLOOD_BURST=B`: B title changes at once every 5 s. Logs one
///   `flood-second` line a second (list applies, store writes, write-to-apply p95) and a `flood-summary`.
/// - `subagent`, `subagents`, `inspector` (`ListStressChatScreens`): a subagent's transcript of
///   `LIST_COUNT` items (`LIST_STREAM=1`: running, a token every 20 ms and a tool call every 500 ms,
///   with 5 sibling subagents changing state once a second), the Subagents list of `LIST_COUNT`
///   subagents nested 3 deep (`LIST_LIVE_HZ`: 10 of them change state and action that often), or
///   the Event Inspector with `LIST_COUNT` records (`LIST_STREAM=1`: 2000 more in one second once the
///   scroll starts; `LIST_LIVE_HZ`: records a second; `LIST_FILTER=TEXT`: the filter is typed a
///   character every 100 ms, then cleared, over and over; `LIST_COUNT=-1`: a chat with no journal).
/// - `CMUX_MOBILE_LIST_GIANT=1` (subagent: one answer taller than the screen; inspector: seq 10 over
///   the 256 KB record cap; chat): every third replayed prompt is a pasted raw log (hundreds of
///   lines with emoji, CJK, tabs, ANSI escapes and unbroken tokens), the GUI stress loop's long rows.
public struct ListStressSettings: Equatable, Sendable {
    public static let shared = ListStressSettings()

    public var screen: String?
    public var count: Int
    public var liveHz: Double?
    public var streams: Bool
    public var sends: Bool
    /// `CMUX_MOBILE_LIST_HOLD_TURN=1`: a sent prompt's turn runs until stopped, with no output.
    public var holdsTurn: Bool
    /// `CMUX_MOBILE_LIST_LEAVE_NEWEST=0`: the chat stays at its newest turn after the send.
    public var leavesNewest: Bool
    /// `CMUX_MOBILE_LIST_TERMINAL_VISIBLE=1` (terminals): the first terminal stays on screen.
    public var terminalVisible: Bool
    /// `CMUX_MOBILE_LIST_OPEN_DELAY=S`: seconds before a transcript opens (default 1), so `SAMPLE` catches the open.
    public var openDelay: Double
    public var passes: Int
    public var speed: Double
    public var settle: Double
    public var exitsWhenDone: Bool
    /// `CMUX_MOBILE_LIST_LARGE_DIFF=0`: no 2400-line file rewrite in the newest replayed turn
    /// (the chat without the diff screen's load).
    public var largeDiff: Bool
    public var pans: Bool
    public var wraps: Bool
    public var splits: Bool
    public var holdX: Double?
    public var holdY: Double?
    /// `CMUX_MOBILE_LIST_PLAIN_CARDS=agent,terminal,browser`: those tab kinds' grid cards
    /// draw a plain fill (the tabs case's per-kind card cost).
    public var plainCards: Set<String>
    /// `CMUX_MOBILE_LIST_NO_CARD_PICTURES=1`: agent cards are never drawn into pictures.
    public var noCardPictures: Bool
    /// `CMUX_MOBILE_LIST_GIANT=1`: giant pasted-log prompts (`MockStressContent.giantPrompt`).
    public var giant: Bool
    /// `CMUX_MOBILE_LIST_TALL_ANSWER=1` (chat): the newest answer is the 240-line log.
    public var tallAnswer: Bool
    /// `CMUX_MOBILE_LIST_TALL_PARAGRAPH=N` (chat): the newest answer is one paragraph of N words
    /// (`MockStressContent.paragraph`), taller than one label draws from about 4,000.
    public var tallParagraph: Int?
    /// `CMUX_MOBILE_LIST_TALL_CODE=N` (chat): the newest answer is one code block of N lines.
    public var tallCode: Int?
    /// `CMUX_MOBILE_LIST_REFRESH_SECONDS=S`: a mock pull to refresh lasting S seconds.
    public var refreshSeconds: Double?
    /// `CMUX_MOBILE_LIST_PULL_TRACE=1`: the per-frame pull-to-refresh trace.
    public var pullTrace: Bool
    /// `CMUX_MOBILE_LIST_FLOOD=N`: N working agents on a fake Mac through the live path.
    public var flood: Int?
    /// `CMUX_MOBILE_LIST_FLOOD_TITLE_HZ=HZ`: title changes per second per flooded agent.
    public var floodTitleHz: Double
    /// `CMUX_MOBILE_LIST_FLOOD_ROWS=M`: workspaces listed at the start (working and idle).
    public var floodRows: Int?
    /// `CMUX_MOBILE_LIST_FLOOD_ADD_SECONDS=S`: a new workspace every S seconds.
    public var floodAddSeconds: Double
    /// `CMUX_MOBILE_LIST_FLOOD_BURST=B`: B title changes at once every 5 s.
    public var floodBurst: Int
    /// `CMUX_MOBILE_LIST_FLOOD_CLOSE_SECONDS=S`, `CMUX_MOBILE_LIST_FLOOD_MOVE_SECONDS=S`: an idle
    /// workspace closes, and one moves to another place in the Mac's order, every S seconds (0,
    /// the default: never). The stress bench's structure churn.
    public var floodCloseSeconds: Double
    public var floodMoveSeconds: Double
    /// `CMUX_MOBILE_LIST_FILTER=TEXT` (inspector): the filter typed while the list scrolls.
    public var filter: String?
    /// `CMUX_MOBILE_LIST_EDGE` (UI tests' edge cases): `removed` (subagent: its chat's records go
    /// while the transcript is open), `offline` (subagent: the Mac goes offline mid-run),
    /// `drop` (inspector: 60 more records arrive, dropping the oldest under the reader), `burst`
    /// (subagent: 1000 items in one main-actor turn; inspector: 2000 records over about 50
    /// frames), `offline` (inspector: no more records).
    /// `late` (subagent, with `LIST_STREAM=1`): the stream starts after `edgeAfter`.
    /// `text` (subagent, with `LIST_STREAM=1`): tokens into one answer only, no other items.
    /// `follow` (subagent): opens on the end, then streams at `LIST_LIVE_HZ` (default 50) after
    /// `edgeAfter`, measuring how far the end gets from the screen (`FollowProbe`).
    public var edge: String?
    /// `CMUX_MOBILE_LIST_EDGE_AFTER=SECONDS` (default 4): when the edge case happens.
    public var edgeAfter: Double

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        screen = environment["CMUX_MOBILE_LIST_SCREEN"]
        count = environment["CMUX_MOBILE_LIST_COUNT"].flatMap(Int.init) ?? 0
        liveHz = environment["CMUX_MOBILE_LIST_LIVE_HZ"].flatMap(Double.init)
        streams = environment["CMUX_MOBILE_LIST_STREAM"] == "1"
        sends = environment["CMUX_MOBILE_LIST_SEND"] == "1"
        holdsTurn = environment["CMUX_MOBILE_LIST_HOLD_TURN"] == "1"
        leavesNewest = environment["CMUX_MOBILE_LIST_LEAVE_NEWEST"] != "0"
        terminalVisible = environment["CMUX_MOBILE_LIST_TERMINAL_VISIBLE"] == "1"
        openDelay = environment["CMUX_MOBILE_LIST_OPEN_DELAY"].flatMap(Double.init) ?? 1
        passes = environment["CMUX_MOBILE_LIST_PASSES"].flatMap(Int.init) ?? 2
        speed = environment["CMUX_MOBILE_LIST_SPEED"].flatMap(Double.init) ?? 2400
        settle = environment["CMUX_MOBILE_LIST_SETTLE"].flatMap(Double.init) ?? 4
        exitsWhenDone = environment["CMUX_MOBILE_LIST_EXIT_WHEN_DONE"] == "1"
        largeDiff = environment["CMUX_MOBILE_LIST_LARGE_DIFF"] != "0"
        pans = environment["CMUX_MOBILE_LIST_PAN"] == "1"
        wraps = environment["CMUX_MOBILE_LIST_WRAP"] == "1"
        splits = environment["CMUX_MOBILE_LIST_SPLIT"] == "1"
        holdX = environment["CMUX_MOBILE_LIST_HOLD_X"].flatMap(Double.init)
        holdY = environment["CMUX_MOBILE_LIST_HOLD_Y"].flatMap(Double.init)
        plainCards = Set((environment["CMUX_MOBILE_LIST_PLAIN_CARDS"] ?? "").split(separator: ",").map(String.init))
        noCardPictures = environment["CMUX_MOBILE_LIST_NO_CARD_PICTURES"] == "1"
        giant = environment["CMUX_MOBILE_LIST_GIANT"] == "1"
        tallAnswer = environment["CMUX_MOBILE_LIST_TALL_ANSWER"] == "1"
        tallParagraph = environment["CMUX_MOBILE_LIST_TALL_PARAGRAPH"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        tallCode = environment["CMUX_MOBILE_LIST_TALL_CODE"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        refreshSeconds = environment["CMUX_MOBILE_LIST_REFRESH_SECONDS"].flatMap(Double.init)
        pullTrace = environment["CMUX_MOBILE_LIST_PULL_TRACE"] == "1"
        flood = environment["CMUX_MOBILE_LIST_FLOOD"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        floodTitleHz = environment["CMUX_MOBILE_LIST_FLOOD_TITLE_HZ"].flatMap(Double.init) ?? 3
        floodRows = environment["CMUX_MOBILE_LIST_FLOOD_ROWS"].flatMap(Int.init)
        floodAddSeconds = environment["CMUX_MOBILE_LIST_FLOOD_ADD_SECONDS"].flatMap(Double.init) ?? 2
        floodBurst = environment["CMUX_MOBILE_LIST_FLOOD_BURST"].flatMap(Int.init) ?? 0
        floodCloseSeconds = environment["CMUX_MOBILE_LIST_FLOOD_CLOSE_SECONDS"].flatMap(Double.init) ?? 0
        floodMoveSeconds = environment["CMUX_MOBILE_LIST_FLOOD_MOVE_SECONDS"].flatMap(Double.init) ?? 0
        filter = environment["CMUX_MOBILE_LIST_FILTER"]
        edge = environment["CMUX_MOBILE_LIST_EDGE"]
        edgeAfter = environment["CMUX_MOBILE_LIST_EDGE_AFTER"].flatMap(Double.init) ?? 4
    }

    /// The id prefix of the workspaces the rig seeds (`ws-s0`, `ws-s1`, ...).
    public static let seededWorkspacePrefix = "ws-s"

    /// Whether row `id` may take the launch marks' `workspaces_list_frame`: with the workspaces
    /// rig, only a row it seeded, not a mock row shown before the seeding replaced them.
    public func countsListFrame(rowID id: String) -> Bool {
        guard screen == "workspaces", count > 0 else { return true }
        return id.hasPrefix(Self.seededWorkspacePrefix) && id.dropFirst(Self.seededWorkspacePrefix.count).first?.isNumber == true
    }

    /// Whether a working row logs each redraw of its elapsed time (the rig's running chat).
    public var logsLabelTicks: Bool { screen != nil && holdsTurn }

    /// Turns the mock agent replays as history: the chat and diff screens' load.
    public var historyTurns: Int {
        screen == "chat" || screen == "diff" || screen == "artifacts" ? count : 0
    }
}

/// Deterministic agent-shaped text for the rig's replayed turns.
enum MockStressContent {
    static let largeDiffLines = 2400

    /// One paragraph of `words` words with no break in it, every tenth word numbered and the last
    /// one "tallend<words>": an answer that is one very long paragraph.
    static func paragraph(words: Int) -> String {
        let filler = ["the", "dialer", "retries", "after", "each", "relay", "answer", "with", "backoff", "capped", "at", "thirty", "seconds"]
        return (0..<max(words - 1, 0)).map { $0 % 10 == 0 ? "w\($0)x" : filler[$0 % filler.count] }.joined(separator: " ") + " tallend\(words)"
    }

    /// A pasted raw log as a prompt: lines of mixed scripts and widths that wrap unevenly, with
    /// emoji and CJK (taller fallback fonts), tabs, ANSI escapes and an unbroken 400-character token.
    static func giantPrompt(_ index: Int, lines: Int = 240) -> String {
        let shapes = [
            "2026-11-03T04:12:%02d.%03dZ INFO  link.dialer attempt=%d mac=Lawrence’s-MacBook-Pro rtt=41ms ✅",
            "\u{1B}[31merror\u{1B}[0m: frame header mismatch at offset %d (expected 9 bytes, got %d) 🔥🔥",
            "\tat CmuxMobileTransport.LinkDialer.connect(mac:timeout:) (LinkDialer.swift:%d:%d)",
            "警告: 接続がタイムアウトしました (試行 %d / %d) — 再試行します 🔁",
            "%d %d",
        ]
        let token = String(repeating: "deadbeef", count: 50)
        return (0..<lines).map { line in
            if line % 37 == 36 { return "payload=\(token)" }
            let shape = shapes[(line + index) % shapes.count]
            return String(format: shape, line % 60, (line * 7) % 1000, line, line * 3)
        }.joined(separator: "\n")
    }

    static func prompt(_ index: Int) -> String {
        if ListStressSettings.shared.giant, index % 3 == 1 { return giantPrompt(index) }
        return ["Make the dialer retry with backoff (#\(index))", "Why does the relay drop frames on cellular?",
         "Add tests for the transport switch", "Summarize what changed since yesterday"][index % 4]
    }

    static func thought(_ index: Int) -> String {
        "The dialer keeps one attempt in flight. Retrying with backoff means a timer per Mac, so I should check how LinkDialer schedules today (pass \(index))."
    }

    static func code(lines: Int, seed: Int, edited: Bool = false) -> String {
        (0..<lines).map { line in
            let changed = edited && (line + seed) % 7 == 0
            return changed
                ? "    let value\(line) = try await dialer.connect(mac: macs[\(line % 9)], timeout: .seconds(\(line % 5 + 2))) // retried"
                : "    let value\(line) = compute(\(line), seed: \(seed)) // keeps the frame header at 9 bytes"
        }.joined(separator: "\n")
    }

    static func testOutput(_ index: Int) -> String {
        (0..<24).map { "Test Case 'LinkDialerTests.testRetry\($0)' passed (0.0\($0 % 9)s)" }.joined(separator: "\n")
            + "\nExecuted 24 tests, with 0 failures in 0.41 (0.44) seconds (run \(index))"
    }

    /// The artifacts rig's files: a screenshot, a page and a PDF per turn (the mock source
    /// serves each by its name).
    static func artifacts(_ index: Int) -> String {
        "Wrote `build/run\(index)/terminal.png`, `build/run\(index)/report.html` and `build/run\(index)/summary.pdf`."
    }

    static func answer(_ index: Int) -> String {
        """
        **Done (#\(index)).** The dialer now retries with exponential backoff, capped at 30 s:

        ```swift
        func retryDelay(attempt: Int) -> Duration {
            .seconds(min(30, 1 << min(attempt, 5)))
        }
        ```

        | Case | Before | After |
        | --- | --- | --- |
        | Wi-Fi drop | gave up | retries 1, 2, 4 s |
        | Cellular | one try | retries until linked |

        - `LinkDialer` keeps one attempt in flight per Mac
        - 24 tests pass, including the new `testRetryCap`
        """
    }

    /// One long answer, streamed in 6-character chunks every 16 ms (about 375 characters a second).
    static let streamedAnswer: String = (0..<40).map { answer($0) }.joined(separator: "\n\n")
}
#endif
