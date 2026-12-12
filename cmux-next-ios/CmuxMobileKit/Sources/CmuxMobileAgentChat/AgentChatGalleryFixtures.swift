// DEBUG and Demo builds only: the gallery's fixtures are never compiled into Production.
#if DEBUG && os(iOS)
import CmuxAgentQuestion
import CmuxMobileModel
import Foundation
import UIKit

/// The agent chat gallery's scenarios (``AgentChatGalleryScenario``): each card, row and state the
/// chat draws, as the records acpmux sends for Claude Code and Codex. Grouped as the audit page is.
@MainActor
enum AgentChatGalleryFixtures {
    // MARK: Building blocks

    /// 2026-12-03 09:00 UTC: every capture shows the same times.
    static let base = Date(timeIntervalSince1970: 1_796_288_400)

    static func at(_ minute: Double) -> Date { base.addingTimeInterval(minute * 60) }

    static func prompt(_ turn: String, _ text: String, at minute: Double = 0, attachments: [AgentAttachment] = []) -> [AgentSessionEvent] {
        [.userMessage(text: text, promptId: "p-\(turn)", turnId: turn, attachments: attachments, at: at(minute)),
         .turnStarted(turnId: turn, at: at(minute))]
    }

    static func say(_ text: String, _ id: String) -> AgentSessionEvent { .update(.agentMessageChunk(text: text, messageId: id)) }
    static func think(_ text: String) -> AgentSessionEvent { .update(.agentThoughtChunk(text: text)) }
    static func call(_ call: ACPToolCall) -> AgentSessionEvent { .update(.toolCall(call)) }

    static func end(_ turn: String, at minute: Double = 1, _ status: AgentTurn.Status = .completed, error: String? = nil) -> AgentSessionEvent {
        .turnResult(turnId: turn, status: status, errorText: error, at: at(minute))
    }

    /// A whole turn: its prompt, its records, and how it ended (nil: still running).
    static func turn(_ id: String, _ text: String, at minute: Double = 0, attachments: [AgentAttachment] = [],
                     _ items: [AgentSessionEvent], ended status: AgentTurn.Status? = .completed, error: String? = nil) -> [AgentSessionEvent] {
        prompt(id, text, at: minute, attachments: attachments) + items + (status.map { [end(id, at: minute + 1, $0, error: error)] } ?? [])
    }

    static func exec(_ id: String, _ command: String, output: String? = nil, exit: Int? = 0,
                     status: ACPToolCall.Status = .completed) -> ACPToolCall {
        ACPToolCall(id: id, title: command, kind: .execute, status: status,
                    content: output.map { [.content(.text($0))] } ?? [],
                    rawInput: .object(["command": .string(command)]),
                    rawOutput: status == .completed || status == .failed ? exit.map { .object(["exit_code": .number(Double($0))]) } : nil)
    }

    static func read(_ id: String, _ path: String, _ text: String = MockScript.readSnippet, status: ACPToolCall.Status = .completed) -> ACPToolCall {
        ACPToolCall(id: id, title: "Read \((path as NSString).lastPathComponent)", kind: .read, status: status,
                    content: status == .completed ? [.content(.text(text))] : [], locations: [.init(path: path)])
    }

    static func search(_ id: String, _ pattern: String, status: ACPToolCall.Status = .completed) -> ACPToolCall {
        ACPToolCall(id: id, title: "Search \(pattern)", kind: .search, status: status,
                    content: status == .completed ? [.content(.text(MockScript.searchOutput))] : [],
                    rawInput: .object(["pattern": .string(pattern)]))
    }

    static func edit(_ id: String, _ diffs: [ACPToolCall.Content], status: ACPToolCall.Status = .completed) -> ACPToolCall {
        let path: String = if case .diff(let path, _, _)? = diffs.first { path } else { MockScript.dialerPath }
        return ACPToolCall(id: id, title: "Edit \((path as NSString).lastPathComponent)", kind: .edit, status: status,
                           content: diffs, locations: [.init(path: path)])
    }

    static let dialer = ACPToolCall.Content.diff(path: MockScript.dialerPath, oldText: MockScript.dialerOld, newText: MockScript.dialerNew)
    static let newKind = ACPToolCall.Content.diff(path: MockScript.kindPath, oldText: nil, newText: MockScript.kindNew)
    static let oneLine = ACPToolCall.Content.diff(path: "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs",
                                                  oldText: smallFile(edited: false), newText: smallFile(edited: true))
    static let largeDiff = ACPToolCall.Content.diff(path: "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTransport/Generated/Frames.swift",
                                                    oldText: MockStressContent.code(lines: 160, seed: 3),
                                                    newText: MockStressContent.code(lines: 160, seed: 3, edited: true))

    static func smallFile(edited: Bool) -> String {
        var lines = (0..<14).map { "    let attempt\($0) = backoff.delay(for: \($0))" }
        if edited {
            lines[6] = "    let attempt6 = backoff.delay(for: 6).jittered(by: 0.2)"
            lines.insert("    // Jitter: phones that lost Wi-Fi together must not retry together.", at: 6)
        }
        return "fn retry_schedule(backoff: &Backoff) {\n" + lines.joined(separator: "\n") + "\n}\n"
    }

    static func lines(_ count: Int, _ make: (Int) -> String) -> String { (1...count).map(make).joined(separator: "\n") }

    static let image = AgentAttachment(id: "att-image", kind: .image, name: "connection-settings.png", data: MockScript.attachmentPNG)

    /// A screenshot-like PNG as base64 (a title bar, a sidebar, lines of text, a tray), the Mac
    /// gallery's ReadImageResult picture: a desktop window, or a phone screen (`tall`).
    static func screenshotPNG(tall: Bool) -> String {
        // width-allow: the pixel size of a fixture picture (a phone screenshot's), never a layout width.
        let size = tall ? CGSize(width: 390, height: 844) : CGSize(width: 880, height: 520)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(hue: 0.61, saturation: 0.18, brightness: 0.96, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(hue: 0.61, saturation: 0.14, brightness: 0.88, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: 34))
            context.fill(CGRect(x: 0, y: 0, width: tall ? 0 : 190, height: size.height))
            UIColor(hue: 0.61, saturation: 0.6, brightness: 0.75, alpha: 1).setFill()
            let left: CGFloat = tall ? 24 : 222
            for line in 0..<8 {
                context.fill(CGRect(x: left, y: 70 + CGFloat(line) * 34, width: min(size.width - left - 18, 200 + CGFloat((line * 53) % 160)), height: 12))
            }
            UIColor(hue: 0.61, saturation: 0.14, brightness: 0.82, alpha: 1).setFill()
            context.fill(CGRect(x: left, y: size.height - 120, width: size.width - left - 32, height: 88))
            UIColor(hue: 0.42, saturation: 0.45, brightness: 0.62, alpha: 1).setFill()
            for chip in 0..<(tall ? 1 : 4) { context.fill(CGRect(x: left + 18 + CGFloat(chip) * 140, y: size.height - 92, width: 120, height: 32)) }
        }
        return image.pngData()?.base64EncodedString() ?? ""
    }

    /// pi's bash call as acpmux relays it (hub/tool_shell.rs), decoded from its records: the
    /// command in its input, its output only in `_meta.terminal_output.data`, one part per update,
    /// and its exit in `rawOutput`.
    static func piBash() -> ACPToolCall {
        var call = ACPToolCall(id: "toolu_1", title: "cargo test -p demo", kind: .execute, status: .inProgress,
                               rawInput: .object(["command": .string("cargo test -p demo"), "cwd": .string("/work/demo")]))
        let records = [
            #"{"toolCallId":"toolu_1","_meta":{"terminal_output":{"terminal_id":"toolu_1","data":"running 2 tests\ntest greet ... FAILED\n"}}}"#,
            #"{"toolCallId":"toolu_1","_meta":{"terminal_output":{"terminal_id":"toolu_1","data":"test parse ... ok\n"}}}"#,
            #"{"toolCallId":"toolu_1","status":"failed","rawOutput":{"exit_code":101},"_meta":{"terminal_output":{"terminal_id":"toolu_1","data":"\ntest result: FAILED. 1 passed; 1 failed\n"},"terminal_exit":{"terminal_id":"toolu_1","exit_code":101,"signal":null}}}"#,
        ]
        for record in records {
            if let update = try? JSONDecoder().decode(ACPToolCallUpdate.self, from: Data(record.utf8)) { call.apply(update) }
        }
        return call
    }

    static let file = AgentAttachment(id: "att-file", kind: .file, name: "crash-2026-12-03.log",
                                      data: Data("Thread 0 Crashed:\n0  cmux  LinkDialer.dial(_:) + 212\n".utf8))

    // MARK: Long content

    static let longPrompt = """
    The phone drops its link to the Mac every time I walk from the office to the kitchen. It reconnects, \
    but the chat shows "Connecting…" for 8 to 12 seconds and the terminal loses its scroll position.

    What I want:
    1. Find why the reconnect takes that long (my guess: the ICE timeout, but check the WireGuard path too).
    2. Keep the terminal's scroll position across a reconnect.
    3. Add a test that walks a phone off Wi-Fi and back, and measure the reconnect before and after.

    Don't change the pairing flow, and keep the relay as the last resort. Write down what you measured.
    """

    /// A person's message with a log pasted in: past twenty lines it folds (`PromptFold`).
    static let pastedLog = "Why does the reconnect take so long? Here's the link log from the last walk to the kitchen:\n\n"
        + lines(60) { n in String(format: "09:%02d:%02d link: %@", 12 + n / 30, (n * 7) % 60, n % 5 == 0 ? "ICE checking (relay, wg, webrtc)" : "keepalive \(n) ok rtt=\(18 + n % 9) ms") }

    static let longAnswer = """
    ## What happens on a Wi-Fi handoff

    The phone keeps one link to the Mac. When Wi-Fi drops, the WebRTC transport waits for **ICE to time out** \
    (8 s) before it tries again, and only then falls back to the relay. The terminal re-attaches from scratch, \
    which is why its scroll position resets.

    ## What I changed

    - The dialer now listens for path changes (`NWPathMonitor`) and redials at once instead of waiting for ICE.
    - Both transports share one backoff with jitter, so a room of phones never retries in step.
    - The terminal keeps its scroll anchor across a re-attach (`TerminalViewport.anchor`).

    ## Measured

    | Path | Before | After |
    | --- | ---: | ---: |
    | Wi-Fi to cellular | 9.8 s | 1.4 s |
    | Cellular to Wi-Fi | 8.1 s | 0.9 s |
    | Relay only | 12.4 s | 2.2 s |

    ## Still open

    The relay's first answer takes about a second on its own; that is the Worker's cold start, not the phone. \
    I left a note in `verify/relay-rtt.md` with the numbers and how to rerun them.

    ## How to check

    1. Install the build on a phone and open a chat.
    2. Walk out of Wi-Fi range and back.
    3. The chat should never say "Connecting…" for more than about two seconds, and the terminal stays where it was.
    """

    static let codeAnswer = """
    The dialer now redials on a path change. The core of it:

    ```swift
    final class LinkDialer {
        private let monitor = NWPathMonitor()

        func start() {
            monitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied else { return }
                Task { await self?.redial(reason: .pathChanged) }
            }
            monitor.start(queue: .global(qos: .userInitiated))
        }
    }
    ```

    Run the tests with:

    ```bash
    swift test --filter LinkDialerTests
    cargo test -p cmux-mobile-link -- --nocapture
    ```

    And the change to the Rust side, as a diff:

    ```diff
    -    let ice_timeout = Duration::from_secs(8);
    +    let ice_timeout = Duration::from_secs(3);
    +    let redial_on_path_change = true;
    ```

    The whole generated table, for reference:

    ```rust
    \(generatedTable)
    ```
    """

    static let generatedTable = lines(40) { n in "pub const FRAME_\(n): FrameKind = FrameKind::new(\(n), \"frame-\(n)\");" }

    static let tableAnswer = """
    Here's how the three transports compare:

    | Transport | Connect | Survives handoff | Needs relay |
    | --- | ---: | :---: | --- |
    | WebRTC | 0.9 s | Yes | Only behind symmetric NAT |
    | WireGuard | 0.4 s | Yes | Never |
    | Relay | 2.2 s | Yes | Always |

    And every reconnect I measured, which is wider than the screen:

    | Run | Phone | Network | Transport | Before (s) | After (s) | Change | Notes |
    | --- | --- | --- | --- | ---: | ---: | ---: | --- |
    | 1 | iPhone 16 Plus | Wi-Fi → LTE | WebRTC | 9.8 | 1.4 | −86% | first run after install |
    | 2 | iPhone 16 Plus | LTE → Wi-Fi | WebRTC | 8.1 | 0.9 | −89% | |
    | 3 | iPhone 17 Pro Max | Wi-Fi → LTE | WireGuard | 6.2 | 0.7 | −89% | |
    | 4 | iPhone 17 Pro Max | relay only | Relay | 12.4 | 2.2 | −82% | Worker cold start |
    """

    static let listsAnswer = """
    # Release checklist

    ## Before the build

    1. Merge the dialer change.
    2. Run the link tests:
       - `swift test --filter LinkDialerTests`
       - `cargo test -p cmux-mobile-link`
    3. Record a handoff on a real phone.

    ## Done

    - [x] Path monitor redials at once
    - [x] Shared backoff with jitter
    - [ ] Relay cold start (follow-up)

    > The relay's cold start is the Worker's, not the phone's. It needs its own change.

    ---

    **Bold**, *italic*, ~~struck~~, `inline code`, and math: the backoff is $d_n = \\min(d_0 \\cdot 2^n, d_{max})$.

    $$
    P(\\text{collision}) = 1 - \\prod_{i=1}^{n} \\left(1 - \\frac{i}{N}\\right)
    $$
    """

    static let linksAnswer = """
    Sources I used:

    - Apple's [NWPathMonitor](https://developer.apple.com/documentation/network/nwpathmonitor) documentation
    - The ICE spec, RFC 8445: https://example.com/rfc/rfc8445
    - Our own notes in [`verify/relay-rtt.md`](cmux-next-ios/verify/relay-rtt.md)
    - The dialer itself: `cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTransport/LinkDialer.swift:42`

    Here is the reconnect chart I made (a markdown image):

    ![Reconnect times before and after](https://cmux.dev/images/reconnect-chart.png)

    And a screenshot the agent saved: ![terminal](cmux-next-ios/verify/screenshots/terminal.png)
    """

    static let streamedAnswer = """
    I'll trace the reconnect first. The link drops when Wi-Fi goes away, and **ICE waits 8 seconds** before it gives up.

    ## The fix

    1. Listen for path changes and redial at once.
    2. Share one backoff, with jitter, between both transports.
    3. Keep the terminal's scroll anchor across a re-attach.

    ```swift
    monitor.pathUpdateHandler = { path in
        guard path.status == .satisfied else { return }
        Task { await dialer.redial(reason: .pathChanged) }
    }
    ```

    | Path | Before | After |
    | --- | ---: | ---: |
    | Wi-Fi to LTE | 9.8 s | 1.4 s |

    That brings a handoff under two seconds.
    """

    static let longOutput = lines(80) { n in
        n % 9 == 0 ? "warning: unused variable `attempt\(n)` --> src/dial.rs:\(n):9"
            : "test link::dial::tests::reconnect_case_\(n) ... ok"
    } + "\n\ntest result: ok. 80 passed; 0 failed; 0 ignored; finished in 4.21s"

    static let thoughtText = """
    The person wants the reconnect under two seconds. The frame layer doesn't care about the transport, so \
    the change lives in the dialer. First: where does the 8 s come from? Probably the ICE timeout in \
    webrtc.rs, but WireGuard has its own handshake retry (5 s) that could also be it.

    Plan: read dial.rs and webrtc.rs, check how MacLink is created, then measure before changing anything. \
    If both paths wait, a path monitor that redials on change fixes both at once.
    """

    // MARK: Scenarios

    static func scenarios() -> [AgentChatGalleryScenario] {
        session + modelRaces + userMessages + answers + reasoning + tools + edits + work + approvals + endings + notices + nextSteps + composer + motion + macPlan + accuracy
    }

    // The real model-race sheet, backed by a fixed session instead of running agents.
    static let modelRacePrompt = "Compare two retry strategies and choose the simpler one."
    static let modelRaceTargets = [
        AgentRaceTarget(harness: "claude", model: "opus-5.5"),
        AgentRaceTarget(harness: "codex", model: "gpt-5.5-codex"),
    ]

    static func modelRace(id: String, parent: String, prompt: String = modelRacePrompt,
                          state: String, targets: [AgentRaceTarget] = modelRaceTargets,
                          cleanupPending: Bool? = nil) -> AgentModelRace {
        let finished = state == "completed" || state == "reviewing"
        let candidates = targets.enumerated().map { index, target in
            AgentRaceCandidate(id: "\(id)-candidate-\(index + 1)", target: target,
                               sessionId: "\(id)-session-\(index + 1)",
                               state: state == "failed" && index == 0 ? "failed" : (finished ? "completed" : "running"),
                               reply: finished ? (index == 0 ? "Use a bounded retry with jitter." : "Use exponential backoff with a fixed ceiling.") : nil,
                               error: state == "failed" && index == 0 ? "The candidate could not finish." : nil)
        }
        return AgentModelRace(id: id, parent: parent, prompt: prompt, state: state, candidates: candidates,
                              reviewerSessionId: "\(id)-reviewer", winnerId: state == "completed" ? candidates.first?.id : nil,
                              reason: state == "completed" ? "The bounded retry handles the failure with fewer moving parts." : nil,
                              createdAt: base.timeIntervalSince1970, updatedAt: base.timeIntervalSince1970,
                              cleanupPending: cleanupPending)
    }

    static var modelRaces: [AgentChatGalleryScenario] {
        let catalog = modelRaceTargets.map { target in
            let harness: GalleryHarness = target.harness == "codex" ? .codex : .claude
            let model = harness.models.first { $0.id == target.model }!
            return AgentHarnessChoice(id: harness.id, name: harness.name, family: harness.id,
                                      models: [.init(id: model.id, name: model.name)])
        }
        let events = turn("race-parent", "Compare candidate answers before continuing.", [
            say("Choose two models and a reviewer from Model race in the chat title menu.", "race-parent-reply"),
        ]) + [.harnessChoices(catalog)]
        return ["compose", "running", "reviewing", "completed", "failed", "cleanup"].map { state in
            let id = "model-race-\(state)"
            return .init(id: id, group: "Model races", title: "Model race: \(state)", events: events,
                         modelRaces: state == "compose" ? [] : [modelRace(id: "gallery-race-\(state)", parent: "gallery-\(id)",
                             state: state == "cleanup" ? "cancelled" : state,
                             cleanupPending: state == "cleanup" ? true : nil)],
                         showModelRaces: state != "compose")
        }
    }

    // Session start, empty and loading states.
    static var session: [AgentChatGalleryScenario] {
        let g = "Session and loading"
        let history = turn("h1", "What does the link framing look like today?",
                           [call(read("h1-r", "cmux-next-ios/rust/cmux-mobile-link/src/frame.rs")), say(MockScript.historyAnswer, "h1-m")])
        return [
            .init(id: "empty-claude", group: g, title: "New chat, Claude (empty state)", usage: 0),
            .init(id: "empty-codex", group: g, title: "New chat, Codex (empty state)", harness: .codex, usage: 0),
            .init(id: "loading-history", group: g, title: "Existing chat, history on its way (the loading line)", loadsHistory: true),
            .init(id: "starting", group: g, title: "A chat the Mac is starting: Starting Claude…", loadsHistory: true, isStarting: true),
            .init(id: "connecting-empty", group: g, title: "Mac offline while the history loads (the connecting line)",
                  status: .disconnected, loadsHistory: true, isOffline: true),
            .init(id: "session-start", group: g, title: "Session started line, one finished turn", events: history),
            .init(id: "earlier-history", group: g, title: "Opened on the newest history: Showing messages since…",
                  events: [.earlierHistory(true)] + history),
            .init(id: "updating-kept", group: g, title: "Kept rows while catching up: Updating…", events: history, loadsHistory: true),
            .init(id: "disconnected-kept", group: g, title: "Kept rows while the Mac is away: Connecting to Studio Mac…",
                  status: .disconnected, events: history + [.status(.disconnected)]),
        ]
    }

    static var userMessages: [AgentChatGalleryScenario] {
        let g = "User messages"
        let label = { (id: String, from: String, body: String) in
            "[message \(id) from \(from) (an agent, not Leo), relayed by the lane-gh broker; its text ends at \"[end of message \(id)]\"]\n\(body)\n[end of message \(id)]"
        }
        let report = label("4f4d68ff", "build-box/lane-3", "**#36125 is green** at `64d6b1b`; the exact-head review is a SHIP.\n\n- the send relay lists other machines' sessions\n- the audit names sender and target, never the text")
        let named: JSONValue = .object(["kind": .string("agent_message"), "from": .string("fromAgent"), "fromName": .string("build-box/lane-3")])
        let fromChief: JSONValue = .object(["kind": .string("session_message"), "from": .string("optchat-home-12"),
                                            "fromName": .string("Chief"), "fromChief": .string("agent_mux")])
        let chiefText = "Please rebase **#36125** on `feat-cmux-next` and post the exact-head build."
        var incoming: [AgentSessionEvent] = []
        for (index, (text, provenance, answer)) in [(report, named, "Noted: #36125 lands once its base-only reds are confirmed."),
                                                     (chiefText, fromChief, "Rebasing now; I'll post the build when it is green.")].enumerated() {
            let id = "in-\(index)"
            incoming += [.userMessage(text: text, promptId: "p-\(id)", turnId: id, attachments: [], at: at(Double(index) * 3))]
            if let parsed = AgentIncoming.parse(text: text, provenance: provenance) { incoming.append(.promptFrom(turnId: id, incoming: parsed)) }
            incoming += [.turnStarted(turnId: id, at: at(Double(index) * 3)), say(answer, "\(id)-m"), end(id, at: Double(index) * 3 + 1)]
        }
        return [
            .init(id: "user-short", group: g, title: "Short prompt and a short answer",
                  events: turn("t1", "Run the link tests and tell me what fails.", [say("All 31 link tests pass. Nothing fails.", "t1-m")])),
            .init(id: "user-long", group: g, title: "Long multi-paragraph prompt",
                  events: turn("t1", longPrompt, [say("I'll start with the dialer and measure before changing anything.", "t1-m")])),
            .init(id: "user-pasted-log", group: g, title: "A pasted 60-line log: folded on 20 lines, Show more",
                  events: turn("t1", pastedLog, [say("The reconnect waits out the 8 s ICE timeout before it tries WireGuard.", "t1-m")])),
            .init(id: "user-pasted-log-open", group: g, title: "The pasted log opened: all of it, Show less",
                  events: turn("t1", pastedLog, [say("The reconnect waits out the 8 s ICE timeout before it tries WireGuard.", "t1-m")]),
                  open: [.prompts]),
            .init(id: "user-attachments", group: g, title: "Prompt with an image and a file attached",
                  events: turn("t1", "Here's the settings screen and the crash log. Why does it crash on Connect?", attachments: [image, file],
                               [say("The crash is in `LinkDialer.dial(_:)`: it force-unwraps the relay URL, which is nil when Settings has no relay.", "t1-m")])),
            .init(id: "user-steer", group: g, title: "A message steered into the running turn", status: .running,
                  events: prompt("t1", "Fix the reconnect delay.") + [call(read("r1", MockScript.dialerPath)),
                          .userMessage(text: "Also keep the terminal's scroll position.", promptId: "p-steer", turnId: "t1", attachments: [], at: at(0.5)),
                          say("Got it, I'll keep the scroll anchor too.", "t1-m")],
                  runningTurn: "t1"),
            .init(id: "incoming-agent", group: g, title: "Another agent's message and a Chief task (incoming cards)", events: incoming),
        ]
    }

    static var answers: [AgentChatGalleryScenario] {
        let g = "Assistant messages"
        func one(_ id: String, _ title: String, _ prompt: String, _ answer: String, harness: GalleryHarness = .claude) -> AgentChatGalleryScenario {
            .init(id: id, group: g, title: title, harness: harness, events: turn("t1", prompt, [say(answer, "t1-m")]))
        }
        return [
            one("answer-short", "Short finished answer (with the action row)", "Is the relay still on?", "Yes. The relay is on and is the last resort after WebRTC and WireGuard."),
            one("answer-long", "Long answer: headings, paragraphs, a table", "Why does the reconnect take so long?", longAnswer),
            one("answer-code", "Code blocks: Swift, bash, diff, a long block", "Show me the change.", codeAnswer),
            one("answer-table", "Tables: a narrow one and a wide one", "Compare the transports.", tableAnswer),
            one("answer-lists", "Lists, task list, quote, rule, inline styles, math", "Make me a release checklist.", listsAnswer),
            one("answer-links-images", "Links, file paths and markdown images", "Where did you get that?", linksAnswer),
            one("answer-codex", "A Codex answer", "Summarize the diff.", "I changed 3 files: the dialer, its tests and the settings screen. The tests pass.", harness: .codex),
            .init(id: "answer-streaming", group: g, title: "Streaming answer (live, mid-stream)", status: .running,
                  events: prompt("t1", "Why does the reconnect take so long?"),
                  live: [.stream(streamedAnswer, messageID: "t1-m", chunk: 6, every: 45)], liveDelay: 300, runningTurn: "t1"),
        ]
    }

    static var reasoning: [AgentChatGalleryScenario] {
        let g = "Reasoning"
        let finished = turn("t1", "Fix the reconnect delay.", [think(thoughtText), say("The delay is the ICE timeout. I'll redial on path changes.", "t1-m")])
        return [
            .init(id: "thought-collapsed", group: g, title: "Thought, collapsed", events: finished),
            .init(id: "thought-expanded", group: g, title: "Thought, expanded", events: finished, open: [.thoughts]),
            .init(id: "thought-streaming", group: g, title: "Thinking (live: last three lines)", status: .running,
                  events: prompt("t1", "Fix the reconnect delay."),
                  live: [.stream(thoughtText, messageID: "", thought: true, chunk: 5, every: 40)], liveDelay: 300, runningTurn: "t1"),
            .init(id: "thought-codex", group: g, title: "Codex reasoning summary, collapsed", harness: .codex,
                  events: turn("t1", "Fix the reconnect delay.", [think("**Checking the dialer**\n\nThe 8 s matches the ICE timeout; the WireGuard handshake retries at 5 s."), say("Found it: the ICE timeout.", "t1-m")])),
        ]
    }

    static var tools: [AgentChatGalleryScenario] {
        let g = "Tool calls"
        let p = "Run the link tests."
        var cut = exec("x1", "cargo test -p cmux-mobile-link -- --nocapture", output: lines(20) { "test link::case_\($0) ... ok" })
        cut.outputCut = ACPToolOutputCut(bytes: 2_400_000, seq: 912)
        return [
            .init(id: "command-running", group: g, title: "Command running (spinner, Working)", status: .running,
                  events: prompt("t1", p) + [call(exec("x1", "cargo test -p cmux-mobile-link", exit: nil, status: .inProgress))], runningTurn: "t1"),
            .init(id: "command-succeeded", group: g, title: "Command succeeded, collapsed",
                  events: turn("t1", p, [call(exec("x1", "cargo test -p cmux-mobile-link", output: MockScript.cargoOutput)), say("All 31 tests pass.", "t1-m")])),
            .init(id: "command-succeeded-open", group: g, title: "Command succeeded, expanded output",
                  events: turn("t1", p, [call(exec("x1", "cargo test -p cmux-mobile-link", output: MockScript.cargoOutput)), say("All 31 tests pass.", "t1-m")]),
                  open: [.tools]),
            .init(id: "command-failed", group: g, title: "Command failed (exit 1), expanded",
                  events: turn("t1", "Run clippy.", [call(exec("x1", "cargo clippy -- -D warnings",
                                                               output: "error: this `if` has identical blocks\n  --> src/frame/decode.rs:41:9\n   |\n41 |     if len > MAX { return Err(TooLong) } else { return Err(TooLong) }\n   |     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^\nerror: could not compile `frame` (lib) due to 1 previous error",
                                                               exit: 1, status: .failed)),
                                                     say("Clippy found one error in `decode.rs`; fixing it next.", "t1-m")]),
                  open: [.tools]),
            .init(id: "command-long-output", group: g, title: "Long output, expanded (capped at 12 lines)",
                  events: turn("t1", p, [call(exec("x1", "cargo test -p cmux-mobile-link", output: longOutput)), say("80 tests pass.", "t1-m")]),
                  open: [.tools]),
            .init(id: "command-output-cut", group: g, title: "Output the Mac sent cut (full output failed to load)",
                  events: turn("t1", p, [call(cut), say("The full log is long; all tests pass.", "t1-m")]), open: [.tools]),
            .init(id: "command-no-output", group: g, title: "Command with no output, expanded",
                  events: turn("t1", "Touch the marker file.", [call(exec("x1", "touch .reconnect-marker")), say("Done.", "t1-m")]), open: [.tools]),
            .init(id: "command-codex", group: g, title: "Codex command (exec) with output, expanded", harness: .codex,
                  events: turn("t1", "Check the tree.", [call(exec("x1", "git status --short", output: " M src/link/dialer.rs\n M src/frame/decode.rs\n?? notes.md")), say("Two files changed, one new note.", "t1-m")]),
                  open: [.tools]),
            .init(id: "read-file", group: g, title: "File read, expanded",
                  events: turn("t1", "What does dial() do?", [call(read("r1", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")), say("It opens one WebRTC stream and wraps it in a `Link`.", "t1-m")]),
                  open: [.tools]),
            .init(id: "search-code", group: g, title: "Code search (grep), expanded",
                  events: turn("t1", "Where is TransportKind used?", [call(search("s1", "TransportKind")), say("In three places: PROTOCOL.md, dial.rs and the Settings screen.", "t1-m")]),
                  open: [.tools]),
            .init(id: "web-search", group: g, title: "Web search and URL fetch (Codex)", harness: .codex,
                  events: turn("t1", "What's the best practice for backoff jitter?", [
                      call(ACPToolCall(id: "w1", title: "Searching the web: tokio backoff jitter best practice", kind: .fetch, status: .completed,
                                       rawInput: .object(["query": .string("tokio backoff jitter best practice")]))),
                      call(ACPToolCall(id: "w2", title: "https://example.com/blogs/architecture/exponential-backoff-and-jitter/", kind: .fetch, status: .completed,
                                       content: [.content(.text("Exponential Backoff And Jitter… \"Full Jitter\" uses sleep = random_between(0, min(cap, base * 2 ** attempt)).")) ])),
                      say("Use full jitter: sleep a random time between 0 and the capped exponential delay.", "t1-m"),
                  ]), open: [.groups, .tools]),
            .init(id: "mcp-tool", group: g, title: "MCP tools (GitHub PR, Linear issue), expanded",
                  events: turn("t1", "Open a PR for this.", [
                      call(ACPToolCall(id: "m1", title: "mcp__github__create_pull_request", kind: .other, status: .completed,
                                       content: [.content(.text("Created pull request #48211: Redial on path change"))],
                                       rawInput: .object(["title": .string("Redial on path change"), "base": .string("feat-cmux-next")]))),
                      say("Opened #48211.", "t1-m-1"),
                      call(ACPToolCall(id: "m2", title: "linear: create_issue", kind: .other, status: .failed,
                                       content: [.content(.text("Error: Linear MCP server is not connected"))])),
                      say("The Linear server isn't connected, so I couldn't file the follow-up.", "t1-m-2"),
                  ]), open: [.tools]),
            .init(id: "other-kinds", group: g, title: "Delete, move, mode switch, generic tool",
                  events: turn("t1", "Clean up the old dialer.", [
                      call(ACPToolCall(id: "o1", title: "Delete OldDialer.swift", kind: .delete, status: .completed, locations: [.init(path: "Sources/OldDialer.swift")])),
                      say("Removed the old dialer.", "t1-m1"),
                      call(ACPToolCall(id: "o2", title: "Move Dialer.swift", kind: .move, status: .completed, locations: [.init(path: "Sources/Transport/Dialer.swift")])),
                      say("Moved the dialer under Transport.", "t1-m2"),
                      call(ACPToolCall(id: "o3", title: "Switch mode", kind: .switchMode, status: .completed)),
                      say("Switched to accept edits.", "t1-m3"),
                      call(ACPToolCall(id: "o4", title: "", kind: .other, status: .completed)),
                      say("Done.", "t1-m4"),
                  ])),
            .init(id: "tool-image-output", group: g, title: "A tool that returned an image (screenshot), expanded",
                  events: turn("t1", "Take a screenshot of the settings page.", [
                      call(ACPToolCall(id: "i1", title: "mcp__playwright__browser_take_screenshot", kind: .other, status: .completed,
                                       content: [.content(.image(mimeType: "image/png", data: MockScript.attachmentPNG?.base64EncodedString() ?? ""))])),
                      say("Here's the settings page.", "t1-m"),
                  ]), open: [.tools]),
            .init(id: "tool-image-closed", group: g, title: "A tool that returned an image, closed: the image at the row's edge",
                  events: turn("t1", "Take a screenshot of the settings page.", [
                      call(ACPToolCall(id: "i1", title: "mcp__playwright__browser_take_screenshot", kind: .other, status: .completed,
                                       content: [.content(.image(mimeType: "image/png", data: MockScript.attachmentPNG?.base64EncodedString() ?? ""))])),
                      say("Here's the settings page.", "t1-m"),
                  ])),
            .init(id: "tool-image-read", group: g, title: "Claude Read of a phone screenshot (PNG): the image, expanded",
                  events: turn("t1", "Look at the screenshot I saved.", [
                      call(ACPToolCall(id: "i1", title: "Read after-tray-expanded.png", kind: .read, status: .completed,
                                       content: [.content(.text("")), .content(.image(mimeType: "image/png", data: Self.screenshotPNG(tall: true)))],
                                       locations: [.init(path: "/tmp/after-tray-expanded.png")])),
                      say("The tray opens upward and covers the composer.", "t1-m"),
                  ]), open: [.tools]),
            .init(id: "tool-images-several", group: g, title: "A tool that returned three images, expanded",
                  events: turn("t1", "Capture the three sizes.", [
                      call(ACPToolCall(id: "i1", title: "mcp__playwright__browser_take_screenshot", kind: .other, status: .completed,
                                       content: [.content(.text("Captured 3 viewports.")),
                                                 .content(.image(mimeType: "image/png", data: Self.screenshotPNG(tall: false))),
                                                 .content(.image(mimeType: "image/png", data: Self.screenshotPNG(tall: true))),
                                                 .content(.image(mimeType: "image/png", data: MockScript.attachmentPNG?.base64EncodedString() ?? ""))])),
                      say("All three sizes are captured.", "t1-m"),
                  ]), open: [.tools]),
            .init(id: "command-codex-formatted", group: g, title: "Codex command that failed before printing (output in rawOutput.formatted_output), expanded",
                  harness: .codex,
                  events: turn("t1", "Read the fetch module.", [
                      call(ACPToolCall(id: "x1", title: "sed -n 1,80p src/net/fetch.ts", kind: .execute, status: .failed,
                                       rawInput: .object(["command": .array([.string("bash"), .string("-lc"), .string("sed -n 1,80p src/net/fetch.ts")])]),
                                       rawOutput: .object(["exit_code": .number(1), "formatted_output": .string("sed: src/net/fetch.ts: No such file or directory")]))),
                      say("That file isn't there; the fetch helpers live in `src/lib/http.ts`.", "t1-m"),
                  ]), open: [.tools]),
            .init(id: "command-pi-terminal", group: g, title: "pi bash call whose output streams as _meta.terminal_output, expanded",
                  events: turn("t1", "Run the demo tests.", [
                      call(Self.piBash()),
                      say("One test fails: `greet` still prints the old string.", "t1-m"),
                  ]), open: [.tools]),
            .init(id: "tool-terminal-output", group: g, title: "Gap: a command whose output is an ACP terminal, expanded",
                  events: turn("t1", "Run the dev server.", [
                      call(ACPToolCall(id: "x1", title: "bun run dev", kind: .execute, status: .completed, content: [.terminal(terminalId: "term-1")],
                                       rawInput: .object(["command": .string("bun run dev")]))),
                      say("The dev server is up on port 5173.", "t1-m"),
                  ]), open: [.tools]),
            // `DisclosureContent`: a row with nothing under it draws no chevron and takes no tap.
            .init(id: "tool-nothing-to-open", group: g, title: "A call that returned nothing (no chevron, no tap) over one that opens",
                  events: turn("t1", "Is the old dialer still used?", [
                      call(ACPToolCall(id: "s0", title: "Search LegacyDialer", kind: .search, status: .completed, content: [],
                                       rawInput: .object(["pattern": .string("LegacyDialer")]))),
                      say("Nothing matches `LegacyDialer`.", "t1-m"),
                      call(read("r1", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")),
                      say("The only dialer is `dial()`.", "t1-m2"),
                  ]), open: [.worked]),
            .init(id: "tool-group", group: g, title: "Grouped calls (reads, search, run), collapsed",
                  events: turn("t1", "Explore the link code.", [
                      call(read("r1", "cmux-next-ios/rust/cmux-mobile-link/src/lib.rs")), call(read("r2", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")),
                      call(read("r3", "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTransport/MacLink.swift")),
                      call(search("s1", "TransportKind")), call(exec("x1", "git log --oneline -5", output: "64d6b1b Redial on path change\n4d81e0c Frame header v2")),
                      say("The link has one entry point, `dial()`, used by `MacLink`.", "t1-m"),
                  ])),
            .init(id: "tool-group-open", group: g, title: "Grouped calls, expanded",
                  events: turn("t1", "Explore the link code.", [
                      call(read("r1", "cmux-next-ios/rust/cmux-mobile-link/src/lib.rs")), call(read("r2", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")),
                      call(search("s1", "TransportKind")), call(exec("x1", "cargo check -p cmux-mobile-link", output: "Finished dev profile in 2.1s", exit: 0)),
                      say("It builds.", "t1-m"),
                  ]), open: [.groups]),
            .init(id: "tool-group-running", group: g, title: "Grouped calls while running (live call under the summary)", status: .running,
                  events: prompt("t1", "Explore the link code.") + [
                      call(read("r1", "cmux-next-ios/rust/cmux-mobile-link/src/lib.rs")), call(read("r2", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")),
                      call(exec("x1", "cargo test -p cmux-mobile-link", exit: nil, status: .inProgress)),
                  ], runningTurn: "t1"),
            .init(id: "tool-group-failed", group: g, title: "Group with a failed call", events: turn("t1", "Check everything.", [
                call(read("r1", "cmux-next-ios/rust/cmux-mobile-link/src/lib.rs")),
                call(exec("x1", "cargo clippy -- -D warnings", output: "error: could not compile `frame`", exit: 1, status: .failed)),
                call(exec("x2", "swift test --filter Link", output: MockScript.swiftTestOutput)),
                say("Swift tests pass; clippy has one error.", "t1-m"),
            ])),
        ]
    }

    static var edits: [AgentChatGalleryScenario] {
        let g = "File edits and diffs"
        return [
            .init(id: "edit-small", group: g, title: "Small edit: one file, a few lines",
                  events: turn("t1", "Add jitter to the retry.", [call(edit("e1", [oneLine])), say("Added 20% jitter.", "t1-m")])),
            .init(id: "edit-new-file", group: g, title: "New file (write)",
                  events: turn("t1", "Add a transport kind.", [call(edit("e1", [newKind])), say("Added `TransportKind`.", "t1-m")])),
            .init(id: "edit-large", group: g, title: "Large diff, collapsed to 12 lines",
                  events: turn("t1", "Regenerate the frames.", [call(edit("e1", [largeDiff])), say("Regenerated.", "t1-m")])),
            .init(id: "edit-large-open", group: g, title: "Large diff, shown in full",
                  events: turn("t1", "Regenerate the frames.", [call(edit("e1", [largeDiff])), say("Regenerated.", "t1-m")]), open: [.diffs]),
            .init(id: "edit-multi-file", group: g, title: "Multi-file edit and the Edited files card",
                  events: turn("t1", "Make the transport switchable.", [
                      call(edit("e1", [newKind, dialer])),
                      call(edit("e2", [oneLine])),
                      say("Three files changed. The dialer picks the transport per Mac.", "t1-m"),
                  ])),
            .init(id: "edit-running", group: g, title: "Edit in progress", status: .running,
                  events: prompt("t1", "Add jitter to the retry.") + [call(ACPToolCall(id: "e1", title: "Edit dial.rs", kind: .edit, status: .inProgress,
                                                                                       locations: [.init(path: "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")]))],
                  runningTurn: "t1"),
            .init(id: "edit-failed", group: g, title: "Edit failed (text not found)",
                  events: turn("t1", "Add jitter to the retry.", [
                      call(ACPToolCall(id: "e1", title: "Edit dial.rs", kind: .edit, status: .failed,
                                       content: [.content(.text("String to replace not found in file.\nString: let attempt6 = backoff.delay(for: 6)"))],
                                       locations: [.init(path: "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")])),
                      say("The edit didn't apply; the file changed under me. Reading it again.", "t1-m"),
                  ]), open: [.tools]),
            .init(id: "edit-codex", group: g, title: "Codex file change (apply_patch)", harness: .codex,
                  events: turn("t1", "Add jitter to the retry.", [
                      call(ACPToolCall(id: "e1", title: "Edit dial.rs", kind: .fileChange, status: .completed, content: [oneLine],
                                       locations: [.init(path: "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")])),
                      say("Patched `dial.rs`.", "t1-m"),
                  ])),
        ]
    }

    static var work: [AgentChatGalleryScenario] {
        let g = "Plans, subagents and who-else"
        let agents: [(id: String, name: String, task: String, call: String)] = [
            ("sa-webrtc", "WebRTC dialer", "Check the WebRTC dialer's ICE timeout and retry path", "tu-1"),
            ("sa-wg", "WireGuard dialer", "Check the WireGuard handshake and the relay fallback", "tu-2"),
            ("sa-tests", "Test runner", "Run the link tests and collect failures", "tu-3"),
        ]
        func subagents(done: Bool) -> [AgentSessionEvent] {
            var out: [AgentSessionEvent] = prompt("t1", "Audit both dialers in parallel.") + [think("Two dialers and the tests can be checked independently.")]
            for (index, agent) in agents.enumerated() {
                out.append(call(ACPToolCall(id: agent.call, title: "Agent: \(agent.name)", kind: .other, status: done ? .completed : .inProgress)))
                out.append(.subagent(AgentSubagentChange(id: agent.id, name: agent.name, task: agent.task, state: .running, toolCallID: agent.call, at: at(Double(index) * 0.1))))
            }
            out.append(.subagentUpdate(subagentID: "sa-webrtc", .toolCall(read("sw-r1", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs"))))
            out.append(.subagentUpdate(subagentID: "sa-webrtc", .agentMessageChunk(text: "The ICE timeout is 8 s.", messageId: "sw-m1")))
            out.append(.subagent(AgentSubagentChange(id: "sa-webrtc", state: .completed, at: at(0.6))))
            if done {
                out.append(.subagent(AgentSubagentChange(id: "sa-wg", state: .completed, at: at(0.8))))
                out.append(.subagent(AgentSubagentChange(id: "sa-tests", state: .failed, at: at(0.9))))
                out += [say(MockScript.subagentAnswer, "t1-m"), end("t1", at: 1)]
            }
            return out
        }
        let wrapUp = ACPToolCall(id: "wu", title: "mcp__acpmux__wrap_up", kind: .other, status: .completed, rawInput: .object([
            "recap": .string("Reconnects now take under 2 s on every path I measured; the terminal keeps its place."),
            "ask": .string("Merge #48211 now?"),
            "actions": .array([.string("Merge"), .string("Hold for review")]),
            "try": .object(["label": .string("Open build"), "url": .string("http://127.0.0.1:17320/reconnect-fast")]),
            "verify": .array([.string("Walk out of Wi-Fi range and back"), .string("The chat never says Connecting… for more than 2 s")]),
            "report": .string("cmux-next-ios/verify/reconnect-report.html"),
        ]))
        return [
            .init(id: "plan-todo", group: g, title: "Plan / todo list (the plan update has no card; a checklist answer)",
                  events: turn("t1", "Plan the reconnect fix first.", [
                      say("## Plan\n\n- [x] Reproduce the 8 s reconnect in a test\n- [ ] Redial on path change\n- [ ] Share one backoff with jitter\n- [ ] Keep the terminal's scroll anchor\n- [ ] Measure before and after", "t1-m"),
                  ])),
            .init(id: "subagents-running", group: g, title: "Subagents running (group card)", status: .running, events: subagents(done: false), runningTurn: "t1"),
            .init(id: "subagents-done", group: g, title: "Subagents finished (one failed)", events: subagents(done: true)),
            .init(id: "who-else", group: g, title: "Who else is working on these files (card)",
                  events: turn("t1", "Change the frame header.", [call(MockAgentSession.whoElseCall()), say("Another session is editing `frame.rs`; I'll wait for its PR.", "t1-m")])),
            .init(id: "wrap-up", group: g, title: "Wrap-up card: recap, ask, Try and Verify",
                  events: turn("t1", "Fix the reconnect delay.", [say("Done. The PR is #48211.", "t1-m"), call(wrapUp)])),
        ]
    }

    static var approvals: [AgentChatGalleryScenario] {
        let g = "Approvals and questions"
        let cargo = exec("x2", "cargo test -p cmux-mobile-link -- --nocapture", exit: nil, status: .pending)
        let claudeOptions = [
            ACPPermissionOption(id: "allow", name: "Allow once", kind: .allowOnce),
            ACPPermissionOption(id: "always", name: "Always allow cargo test in this workspace", kind: .allowAlways),
            ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce),
        ]
        let request = ACPPermissionRequest(id: "perm-1", toolCall: cargo, options: claudeOptions, cwd: "~/Development/cmux")
        let pending = prompt("t1", "Run the Rust tests.") + [say("The Swift tests pass. I need to run the Rust tests:", "t1-m"), call(cargo), .permissionRequest(request)]
        let editCall = ACPToolCall(id: "e9", title: "Edit LinkDialer.swift", kind: .edit, status: .pending, content: [dialer],
                                   locations: [.init(path: MockScript.dialerPath)])
        let editRequest = ACPPermissionRequest(id: "perm-edit", toolCall: editCall, options: [
            ACPPermissionOption(id: "allow", name: "Allow", kind: .allowOnce),
            ACPPermissionOption(id: "always", name: "Allow all edits this session", kind: .allowAlways),
            ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce),
        ], cwd: "~/Development/cmux")
        let plan = """
        ## Plan: fast reconnect

        1. Add a path monitor to `LinkDialer` that redials on change.
        2. Share one jittered backoff between WebRTC and WireGuard.
        3. Keep the terminal's scroll anchor across a re-attach.
        4. Add a handoff test and measure before and after.
        """
        let exitPlan = ACPToolCall(id: "plan-1", title: "ExitPlanMode", kind: .switchMode, status: .pending, rawInput: .object(["plan": .string(plan)]))
        let planRequest = ACPPermissionRequest(id: "perm-plan", toolCall: exitPlan, options: [
            ACPPermissionOption(id: "acceptEdits", name: "Yes, and auto-accept edits", kind: .allowAlways),
            ACPPermissionOption(id: "default", name: "Yes, and manually approve edits", kind: .allowOnce),
            ACPPermissionOption(id: "plan", name: "No, keep planning", kind: .rejectOnce),
        ], cwd: "~/Development/cmux", plan: plan)
        let codexCall = exec("x3", "git push origin feat/transport-switch", exit: nil, status: .pending)
        let codexRequest = ACPPermissionRequest(id: "perm-codex", toolCall: codexCall, options: [
            ACPPermissionOption(id: "accept", name: "Yes", kind: .allowOnce),
            ACPPermissionOption(id: "acceptForSession", name: "Yes, and don't ask again this session", kind: .allowAlways),
            ACPPermissionOption(id: "decline", name: "No, and tell Codex what to do differently", kind: .rejectOnce),
        ], cwd: "~/Development/cmux")
        func resolved(_ option: String?, _ n: Int) -> [AgentSessionEvent] {
            let id = "r\(n)"
            let tool = exec("x-\(id)", ["cargo test -p cmux-mobile-link", "rm -rf target/", "git push --force", "brew install ffmpeg"][n], exit: nil, status: .pending)
            let req = ACPPermissionRequest(id: "perm-\(id)", toolCall: tool, options: claudeOptions, cwd: "~/Development/cmux")
            return prompt(id, ["Run the tests.", "Clean the build.", "Push it.", "Install ffmpeg."][n], at: Double(n) * 2)
                + [call(tool), .permissionRequest(req), .permissionDecision(permissionId: req.id, optionId: option),
                   say(option == "deny" ? "Skipped, as you asked." : option == nil ? "Cancelled." : "Done.", "\(id)-m"),
                   end(id, at: Double(n) * 2 + 1, option == nil ? .cancelled : .completed)]
        }
        let question = MockScript.question(session: "gallery", id: "q-1")
        let answered = prompt("t1", "Wire up the transport setting.") + [say(MockScript.beforeQuestion, "t1-m"), .question(question),
            .questionAnswered(questionId: "q-1", answer: AgentQuestionAnswer(selections: ["default": .init(optionIDs: ["webrtc"]),
                                                                                         "surfaces": .init(optionIDs: ["connection", "per-mac"])])),
            say("WebRTC on cellular, the switch in Settings and per Mac. Wiring it up.", "t1-m2"), end("t1")]
        let elevation = AgentElevationAsk(id: "elev-1", argv: ["launchctl", "kickstart", "-k", "system/com.openssh.sshd"],
                                          reason: "Restart sshd so the new port in sshd_config applies.", host: "Studio Mac",
                                          timeoutSecs: 120, nonce: "gallery-nonce", instance: "gallery")
        return [
            .init(id: "permission-command", group: g, title: "Permission pending: run a command (bar replaces composer)",
                  status: .waiting, events: pending, runningTurn: "t1"),
            .init(id: "permission-approving", group: g, title: "Permission: allow on its way (Sending…)",
                  status: .waiting, events: pending, holdsAnswers: true, runningTurn: "t1",
                  after: { store in if let p = store.pendingPermission { store.respond(to: p.request, option: p.request.options.first) } }),
            .init(id: "permission-reply-instead", group: g, title: "Permission: Reply instead (composer, deny with a message)",
                  status: .waiting, events: pending, replyInstead: true, runningTurn: "t1"),
            .init(id: "permission-edit", group: g, title: "Permission pending: edit files", status: .waiting,
                  events: prompt("t1", "Make the dialer redial on path change.") + [call(editCall), .permissionRequest(editRequest)], runningTurn: "t1"),
            .init(id: "permission-plan", group: g, title: "Plan approval (exit plan mode)", status: .waiting,
                  events: prompt("t1", "Plan the reconnect fix.") + [call(exitPlan), .permissionRequest(planRequest)], runningTurn: "t1"),
            .init(id: "permission-codex", group: g, title: "Codex approval (its own option names)", harness: .codex, status: .waiting,
                  events: prompt("t1", "Push the branch.") + [say("Pushing needs your OK:", "t1-m"), call(codexCall), .permissionRequest(codexRequest)], runningTurn: "t1"),
            .init(id: "permission-resolved", group: g, title: "Resolved: allowed once, always, denied, cancelled",
                  events: resolved("allow", 0) + resolved("always", 1) + resolved("deny", 2) + resolved(nil, 3)),
            .init(id: "question-pending", group: g, title: "Question pending (AskUserQuestion, 2 items)", status: .waiting,
                  events: prompt("t1", "Wire up the transport setting.") + [say(MockScript.beforeQuestion, "t1-m"), .question(question)], runningTurn: "t1"),
            .init(id: "question-answered", group: g, title: "Question answered", events: answered),
            .init(id: "elevation", group: g, title: "Sudo request (elevation card)", status: .waiting,
                  events: prompt("t1", "Move sshd to port 2222.") + [say("I changed `sshd_config`. Restarting sshd needs root:", "t1-m"), .elevationRequest(elevation)],
                  runningTurn: "t1"),
        ]
    }

    static var endings: [AgentChatGalleryScenario] {
        let g = "Errors, stops and notices"
        func failed(_ id: String, _ title: String, _ error: String?, harness: GalleryHarness = .claude) -> AgentChatGalleryScenario {
            .init(id: id, group: g, title: title, harness: harness,
                  events: turn("t1", "Fix the reconnect delay.", [call(read("r1", MockScript.dialerPath))], ended: .failed, error: error))
        }
        return [
            failed("failed-generic", "Turn failed: no message", nil),
            failed("failed-rate-limit", "Turn failed: rate limited (429)",
                   #"API Error: 429 {"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed your account's rate limit. Please try again later."}}"#),
            failed("failed-overloaded", "Turn failed: overloaded (529)", #"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#),
            failed("failed-unreachable", "Turn failed: can't reach the provider", "API Error: Connection error. getaddrinfo ENOTFOUND api.anthropic.com"),
            failed("failed-login", "Turn failed: signed out (/login)", "OAuth token has expired. Please obtain a new token or refresh your existing token. · Please run /login"),
            failed("failed-codex", "Codex turn failed: stream disconnected",
                   "stream disconnected before completion: error sending request for url (https://chatgpt.com/backend-api/codex/responses)", harness: .codex),
            .init(id: "stopped", group: g, title: "Stopped by the person",
                  events: turn("t1", "Run the whole suite.", [call(exec("x1", "cargo test --workspace", exit: nil, status: .inProgress))], ended: .cancelled)),
            .init(id: "retrying", group: g, title: "Retrying a busy model (529): Waiting for capacity", status: .running,
                  events: prompt("t1", "Fix the flaky upload test") + [.retrying(attempt: 2, maxAttempts: 10, status: 529)], runningTurn: "t1"),
            .init(id: "retrying-unavailable", group: g, title: "Retrying an unreachable model: Model API unavailable, retrying…", status: .running,
                  events: prompt("t1", "Fix the flaky upload test") + [.retrying(attempt: 3, maxAttempts: 14, status: nil, busy: false)], runningTurn: "t1"),
            .init(id: "client-error", group: g, title: "Client error in the top toast",
                  events: turn("t1", "Is the relay on?", [say("Yes.", "t1-m")]),
                  draft: "Turn the relay off for this Mac.",
                  after: { store in store.clientError = "Couldn't reach Studio Mac. Your message is still in the composer." }),
            .init(id: "prompt-not-sent", group: g, title: "Message not sent: the draft comes back with the reason",
                  events: turn("t1", "Is the relay on?", [say("Yes.", "t1-m")]) + [
                      .promptNotSent(text: "Turn the relay off for this Mac.", attachments: [], promptID: "p-lost", reason: AgentChatStore.unreachableNotSentReason(macName: "Studio Mac", seconds: 10)),
                  ]),
            .init(id: "mac-refusal", group: g, title: "The Mac's own refusal, as it comes",
                  events: turn("t1", "Is the relay on?", [say("Yes.", "t1-m")]),
                  after: { store in store.clientError = "Full access is off for this device: turn it on for this device in Settings > Devices on the Mac" }),
            .init(id: "queue-paused", group: g, title: "Failed turn holds the queue (Resume)",
                  events: turn("t1", "Fix the reconnect delay.", [call(read("r1", MockScript.dialerPath))], ended: .failed,
                               error: #"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
                      + [.queued(text: "Then run the tests.", promptId: "q1", position: 1), .queued(text: "And open a PR.", promptId: "q2", position: 2),
                         .queuePaused(true, reason: nil)]),
        ]
    }

    /// acpmux's notes in the transcript (`AgentNotice`), as the Mac's `agent-pane.compaction-note`
    /// gallery draws them: compactions, a move to the fallback harness, a policy the harness can't
    /// keep, a host's line.
    static var notices: [AgentChatGalleryScenario] {
        let g = "Errors, stops and notices"
        func note(_ seq: Int, _ kind: AgentNotice.Kind, at minute: Double = 0.2) -> AgentSessionEvent {
            let id = switch kind {
            case .compaction: "compaction-\(seq)"
            case .failover: "failover-\(seq)"
            case .policyUnenforced: "policy-\(seq)"
            case .host: "host-\(seq)"
            }
            return .notice(AgentNotice(id: id, kind: kind, at: at(minute)))
        }
        func compaction(_ state: AgentNotice.Compaction.State, reason: String? = nil, error: String? = nil,
                        pre: Int? = nil, post: Int? = nil) -> AgentNotice.Kind {
            .compaction(.init(state: state, trigger: "auto", reason: reason, error: error, preTokens: pre, postTokens: post))
        }
        let migrate = "Finish the migration and run the tests"
        let resumed = "Picking up where we left off: the migration is applied, running the tests now."
        let sidebar = prompt("t1", "Fix the sidebar spacing") + [say("Fixed: the rows now use the 8 pt grid.", "t1-m"), end("t1", at: 23.0 / 60)]
        return [
            .init(id: "notice-compaction-account", group: g, title: "Compacted to move to another account (folds with the turn)",
                  events: prompt("t1", migrate) + [note(5, compaction(.completed, reason: "account_switch", pre: 412_000, post: 18_400)),
                                                   say(resumed, "t1-m"), end("t1", at: 41.0 / 60)]),
            .init(id: "notice-compaction-open", group: g, title: "Compacted to move to another account, Worked for open",
                  events: prompt("t1", migrate) + [note(5, compaction(.completed, reason: "account_switch", pre: 412_000, post: 18_400)),
                                                   say(resumed, "t1-m"), end("t1", at: 41.0 / 60)], open: [.worked]),
            .init(id: "notice-cache-expiry", group: g, title: "Compacted before the prompt cache expired (after the turn)",
                  events: sidebar + [note(9, compaction(.completed, reason: "cache_expiry", pre: 412_000, post: 31_000), at: 5)]),
            .init(id: "notice-cache-expiry-running", group: g, title: "Compacting before the prompt cache expires (running, idle chat)",
                  events: sidebar + [note(9, compaction(.running, reason: "cache_expiry"), at: 5)]),
            .init(id: "notice-compaction-running", group: g, title: "/compact failed, then /compact running (live line)", status: .running,
                  events: prompt("t1", "/compact") + [note(2, compaction(.failed, error: "Prompt is too long")), end("t1", at: 0.3)]
                      + prompt("t2", "/compact", at: 1) + [note(6, compaction(.running), at: 1.1)], runningTurn: "t2"),
            .init(id: "notice-compaction-unheard", group: g, title: "Compaction whose end was never heard: Compaction ended",
                  events: prompt("t1", migrate) + [note(5, compaction(.running, reason: "account_switch")), say(resumed, "t1-m"), end("t1", at: 0.5)]),
            .init(id: "notice-failover", group: g, title: "Moved to the fallback harness after a usage limit",
                  events: prompt("t1", "Keep going on the refactor") + [note(5, .failover(from: "claude-sr2", to: "codex")),
                                                                         say("Continuing the refactor from the restored context.", "t1-m"), end("t1", at: 0.2)]),
            .init(id: "notice-policy-opencode", group: g, title: "OpenCode: its own settings decide what it asks (above the first prompt)",
                  events: [note(1, .policyUnenforced(policy: "approve-reads", ownSettings: true), at: -0.1)]
                      + prompt("t1", "Tidy the README") + [say("Done: the install section now comes first.", "t1-m"), end("t1", at: 0.15)]),
            .init(id: "notice-policy-pi", group: g, title: "Pi: never asks, so Deny all has no effect (above the first prompt)",
                  events: [note(1, .policyUnenforced(policy: "deny-all", ownSettings: false), at: -0.1)]
                      + prompt("t1", "Summarize the open issues")
                      + [say("There are three: the flaky upload test, the slow cold start and the missing Thai strings.", "t1-m"), end("t1", at: 0.1)]),
            .init(id: "notice-host", group: g, title: "A line from the host (cmux Cloud resized the machine)",
                  events: sidebar + [note(9, .host("Resized to L (8 vCPU, 32 GB) by the agent: the build ran out of memory"), at: 3)]),
            .init(id: "notice-records", group: g, title: "acpmux's records, through the live decoder: policy, retry, compaction, failover, host line",
                  load: { macPlanRecords?(noticeRecords) ?? [] }),
        ]
    }

    /// One chat's acpmux records (`{seq, at, dir, kind, msg}`), as `_acpmux/events` sends them: the
    /// policy note logged as the chat started, a busy model's retry, a compaction that runs and
    /// completes, the move to the fallback harness, the answer, the turn's end and a host's line.
    static let noticeRecords: String = {
        let start = base.timeIntervalSince1970 * 1000
        func record(_ seq: Int, _ seconds: Double, _ dir: String, _ kind: String, _ msg: String) -> String {
            #"{"sessionId":"gallery","seq":\#(seq),"at":\#(Int(start + seconds * 1000)),"dir":"\#(dir)","kind":"\#(kind)","msg":\#(msg)}"#
        }
        func update(_ body: String) -> String { #"{"method":"session/update","params":{"sessionId":"gallery","update":\#(body)}}"# }
        return [
            record(1, -5, "mux", "policy_unenforced",
                   #"{"policy":"approve-reads","modeId":null,"reason":"opencode decides what it asks in its own settings"}"#),
            record(2, 0, "mux", "user_message", #"{"turnId":"t1","promptId":"p1","text":"Keep going on the refactor"}"#),
            record(3, 0, "mux", "turn_started", #"{"turnId":"t1"}"#),
            record(4, 3, "mux", "turn_retrying", #"{"turnId":"t1","attempt":1,"maxRetries":10,"errorStatus":529,"line":"busy"}"#),
            record(5, 9, "in", "session/update",
                   update(#"{"sessionUpdate":"compaction","state":"running","trigger":"auto","reason":"account_switch"}"#)),
            record(6, 20, "in", "session/update",
                   update(#"{"sessionUpdate":"compaction","state":"completed","trigger":"auto","preTokens":412000,"postTokens":18400}"#)),
            record(7, 21, "mux", "failover", #"{"from":"claude-sr2","to":"codex","reason":"usage_limit","turnId":"t1"}"#),
            record(8, 26, "in", "session/update",
                   update(#"{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"Continuing the refactor from the restored context."}}"#)),
            record(9, 30, "mux", "turn_result", #"{"turnId":"t1","status":"completed"}"#),
            record(10, 200, "mux", "host_notice",
                   #"{"text":"Resized to L (8 vCPU, 32 GB) by the agent: the build ran out of memory","source":"cloud"}"#),
        ].joined(separator: "\n")
    }()

    static var nextSteps: [AgentChatGalleryScenario] {
        let g = "Next-step asks"
        let ask = "Done with the dialer: reconnects take under 2 s now.\n\n**[taste]** Which transport should be the default on cellular?\n- WebRTC\n- WireGuard\n"
        return [
            .init(id: "next-step", group: g, title: "Tagged ask with answers (next-step card)", events: turn("t1", "Fix the reconnect delay.", [say(ask, "t1-m")])),
            .init(id: "next-step-yesno", group: g, title: "Yes/no ask (outward)",
                  events: turn("t1", "Fix the reconnect delay.", [say("All green.\n\n[outward] Should I merge #48211? My pick: yes.", "t1-m")])),
            .init(id: "next-step-answered", group: g, title: "Ask answered by the next prompt (folded)",
                  events: turn("t1", "Fix the reconnect delay.", [say(ask, "t1-m")]) + turn("t2", "WebRTC", at: 2, [say("WebRTC it is.", "t2-m")])),
        ]
    }

    static var composer: [AgentChatGalleryScenario] {
        let g = "Composer, header and chrome"
        let finished = turn("t1", "Run the link tests.", [call(exec("x1", "cargo test -p cmux-mobile-link", output: MockScript.cargoOutput)),
                                                          say("All 31 tests pass.", "t1-m")])
        var long: [AgentSessionEvent] = []
        for n in 0..<6 {
            long += turn("l\(n)", "Step \(n + 1): \(["read the dialer", "measure", "change the backoff", "test", "measure again", "write it up"][n]).", at: Double(n) * 3,
                         [call(read("lr\(n)", MockScript.dialerPath)), say(longAnswer, "l\(n)-m")])
        }
        return [
            .init(id: "composer-collapsed", group: g, title: "Composer collapsed (Reply to…)", events: finished),
            .init(id: "composer-draft", group: g, title: "Composer expanded with a draft, model pill and context ring",
                  events: finished, usage: 151_000, draft: "Now make the relay the last resort and measure it."),
            .init(id: "composer-focused", group: g, title: "Composer focused (keyboard up)", events: finished, focus: true),
            .init(id: "composer-attachments", group: g, title: "Composer with an image and a file attached",
                  events: finished, draft: "Why does it crash here?", attachments: [image, file]),
            .init(id: "composer-slash", group: g, title: "Slash commands list", events: finished, draft: "/", focus: true),
            // A session that read files, with the field focused: "@" and what follows stay plain text
            // (no file list over the composer), `AgentChatAtSignPlainTextUITests`.
            .init(id: "composer-at-text", group: g, title: "@ typed as plain text in a session that read files", events: finished + turn("t2", "Read the dialer files.", at: 2, [
                call(read("m1", MockScript.dialerPath)), call(read("m2", MockScript.kindPath)), call(read("m3", "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")),
                say("Read them.", "t2-m"),
            ]), focus: true),
            .init(id: "composer-plan-mode", group: g, title: "Model pill in Plan mode, high effort", events: finished + [
                .update(.currentMode("plan")),
                .update(.configOptions([ACPConfigOption(id: "effort", name: "Effort", category: "thought_level", currentValue: "high", options: [
                    .init(value: "low", name: "Low"), .init(value: "medium", name: "Medium"), .init(value: "high", name: "High"),
                ])])),
            ], draft: "Plan the relay change."),
            .init(id: "composer-codex", group: g, title: "Codex composer (model pill, full access mode)", harness: .codex,
                  events: finished + [.update(.currentMode("full-access"))], draft: "Push it."),
            .init(id: "context-full", group: g, title: "Context nearly full (ring at 96%)", events: finished, usage: 192_000, draft: "Keep going."),
            .init(id: "working", group: g, title: "Agent working: Working label and Stop in the capsule", status: .running,
                  events: prompt("t1", "Fix the reconnect delay.") + [think("Reading the dialer first."), call(read("r1", MockScript.dialerPath)),
                                                                     say("The dialer waits for ICE to time out before it redials.", "t1-m")],
                  runningTurn: "t1"),
            .init(id: "working-stop", group: g, title: "Agent working, composer open: Stop button", status: .running,
                  events: prompt("t1", "Fix the reconnect delay.") + [call(read("r1", MockScript.dialerPath))], focus: true, runningTurn: "t1"),
            .init(id: "queued", group: g, title: "Queued messages over the composer", status: .running,
                  events: prompt("t1", "Fix the reconnect delay.") + [call(read("r1", MockScript.dialerPath)),
                          .queued(text: "Then run the tests.", promptId: "q1", position: 1),
                          .queued(text: "And open a PR with the numbers from the handoff test in the description.", promptId: "q2", position: 2)],
                  runningTurn: "t1"),
            .init(id: "queue-draft", group: g, title: "Draft while running: Send becomes Queue", status: .running,
                  events: prompt("t1", "Fix the reconnect delay.") + [call(read("r1", MockScript.dialerPath))],
                  draft: "Also check the relay.", runningTurn: "t1"),
            .init(id: "jump-to-bottom", group: g, title: "Long transcript scrolled up: jump-to-bottom button", events: long),
            .init(id: "jump-running", group: g, title: "Jump-to-bottom while the agent works (the arrow alone, no spinner)", status: .running,
                  events: long + prompt("l6", "One more pass.", at: 20) + [call(exec("lx", "cargo test", exit: nil, status: .inProgress))], runningTurn: "l6"),
        ]
    }

    /// Animated states for the recordings: each plays on its own after the screen opens.
    static var motion: [AgentChatGalleryScenario] {
        let g = "Motion (recorded)"
        let dial = "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs"
        let run: [GalleryStep] = [
            .stream("Checking the dialer before changing it.", messageID: "", thought: true, chunk: 4, every: 50),
            .event(call(read("r1", dial, status: .inProgress))), .wait(700),
            .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "r1", status: .completed, content: [.content(.text(MockScript.readSnippet))])))),
            .event(call(search("s1", "ice_timeout", status: .inProgress))), .wait(700),
            .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "s1", status: .completed, content: [.content(.text(MockScript.searchOutput))])))),
            .event(call(exec("x1", "cargo test -p cmux-mobile-link", exit: nil, status: .inProgress))), .wait(2200),
            .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "x1", status: .completed, content: [.content(.text(MockScript.cargoOutput))],
                                                             rawOutput: .object(["exit_code": .number(0)]))))),
            .event(call(ACPToolCall(id: "e1", title: "Edit dial.rs", kind: .edit, status: .inProgress, locations: [.init(path: dial)]))), .wait(900),
            .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "e1", status: .completed, content: [oneLine])))),
            .stream("Added jitter to the retry; the tests pass.", messageID: "t1-m", chunk: 5, every: 45),
            .event(end("t1", at: 1)),
        ]
        return [
            .init(id: "motion-streaming", group: g, title: "Streaming an answer, start to finish", status: .running,
                  events: prompt("t1", "Why does the reconnect take so long?"),
                  live: [.stream(streamedAnswer, messageID: "t1-m", chunk: 6, every: 45), .event(end("t1", at: 1))], liveDelay: 1200, runningTurn: "t1"),
            .init(id: "motion-tools", group: g, title: "Thinking, tools running and finishing, an edit landing", status: .running,
                  events: prompt("t1", "Add jitter to the retry."), live: run, liveDelay: 1200, runningTurn: "t1"),
            .init(id: "motion-disclosure", group: g, title: "Expand and collapse: thought, group, command, diff",
                  events: turn("t1", "Explore, then fix.", [think(thoughtText), call(read("r1", MockScript.dialerPath)), call(search("s1", "TransportKind")),
                                                           say("Running the tests now.", "t1-m1"),
                                                           call(exec("x1", "cargo test -p cmux-mobile-link", output: MockScript.cargoOutput)),
                                                           call(edit("e1", [largeDiff])), say("Fixed and regenerated.", "t1-m2")])),
            .init(id: "motion-permission", group: g, title: "Permission arrives, is allowed, the command runs", status: .running,
                  events: prompt("t1", "Run the Rust tests."),
                  live: [
                      .stream("I need to run the Rust tests:", messageID: "t1-m", chunk: 5, every: 40),
                      .event(call(exec("x2", "cargo test -p cmux-mobile-link", exit: nil, status: .pending))),
                      .event(.permissionRequest(ACPPermissionRequest(id: "perm-live", toolCall: exec("x2", "cargo test -p cmux-mobile-link", exit: nil, status: .pending), options: [
                          ACPPermissionOption(id: "allow", name: "Allow once", kind: .allowOnce),
                          ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce),
                      ], cwd: "~/Development/cmux"))),
                      .wait(2500),
                      .event(.permissionDecision(permissionId: "perm-live", optionId: "allow")),
                      .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "x2", status: .inProgress)))), .wait(1800),
                      .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "x2", status: .completed, content: [.content(.text(MockScript.cargoOutput))],
                                                                       rawOutput: .object(["exit_code": .number(0)]))))),
                      .stream("All 31 pass.", messageID: "t1-m2", chunk: 4, every: 40),
                      .event(end("t1", at: 1)),
                  ], liveDelay: 1200, runningTurn: "t1"),
        ]
    }
}
#endif
