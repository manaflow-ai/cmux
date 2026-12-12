#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileTransport
import Foundation

/// `-cmux-mobile-demo agent-link-*`: the Claude tab of `ws-cmux` on "Demo Mac", read over acpmux's
/// protocol by a real ``AcpmuxHub`` from an in-app channel (``DemoAcpmuxChannel``), so the chat
/// says what the live code says (LinkNoticeCopyUITests):
/// - `agent-link-timeout`: the chat's catch-up read times out (the link's write of
///   `_acpmux/attach` ran out of time), as on Aziz's phone 2026-12-05, whose top toast read
///   "reconnecting to the Mac";
/// - `agent-link-offline`: the same read finds the Mac offline;
/// - `agent-bg-done`: a running turn with three background commands' ends waiting behind it
///   (`bg-done-<task>`, acpmux's notices) and one message of the person's queued.
/// - `agent-bg-done-ran`: four such ends after they ran as the agent's turns: one acknowledged,
///   one that failed and was answered, one finished whose exit is not verified, one still running.
/// - `agent-bg-done-live`: the chat idle after the person's turn, then two ends run straight into
///   it, live, each as acpmux writes its records: one that failed and is answered, then one whose
///   exit is not verified, acknowledged.
/// Only the live code reads the bytes; the scene makes nothing else up.
extension DemoDriver {
    nonisolated static let linkNoticeNames: Set<String> = ["agent-link-timeout", "agent-link-offline", "agent-bg-done",
                                                                     "agent-bg-done-ran", "agent-bg-done-live"]

    func linkNotice(_ name: String) async {
        let attach: DemoAcpmuxChannel.Attach = switch name {
        case "agent-link-timeout": .fails("timeout")
        case "agent-link-offline": .fails("offline")
        case "agent-bg-done-ran": .answers(DemoAcpmuxChannel.backgroundTurns)
        case "agent-bg-done-live": .idle(DemoAcpmuxChannel.idleTurn)
        default: .answers(DemoAcpmuxChannel.backgroundEnds)
        }
        let hub = AcpmuxHub()
        Self.linkNoticeHub = hub
        let channel = DemoAcpmuxChannel(attach: attach)
        await hub.bind(channel)
        AgentSessionDirectory.shared.makeSource = { summary in
            var summary = summary
            summary.macName = "Demo Mac"
            return hub.source(sessionID: DemoAcpmuxChannel.sessionID, summary: summary)
        }
        shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        guard name == "agent-bg-done-live" else { return }
        // The chat has caught up and sits idle; then acpmux writes each end's records as it runs.
        await pause(5.0)
        for records in DemoAcpmuxChannel.liveEnds {
            channel.push(records)
            await pause(2.5)
        }
    }

    /// The scene's hub, kept for the life of the app (the directory's sources hold it weakly).
    @MainActor static var linkNoticeHub: AcpmuxHub?
}

/// acpmux's end of one chat's channel for the `agent-link-*` scenes: it answers the hello and the
/// list, and the chat's catch-up read as ``Attach`` says. Writes of anything else are answered `{}`.
final class DemoAcpmuxChannel: LinkChannel, @unchecked Sendable {
    static let sessionID = "demo-link-notice"

    enum Attach {
        /// The write of `_acpmux/attach` fails with this link error code (the channel stays up).
        case fails(String)
        /// The read answers with these records (`{dir, kind, msg}`), the turn still running.
        case answers([[String: Any]])
        /// The read answers with these records, the agent idle; later records come by ``push(_:)``.
        case idle([[String: Any]])
    }

    let id: UInt32 = 1
    private let attach: Attach
    /// The seq of the last record written (the read's, then each pushed one). Only the scene's
    /// main-actor driver pushes.
    private var lastSeq = 0
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(attach: Attach) {
        self.attach = attach
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String, let id = object["id"] else { return }
        let status = if case .idle = attach { "idle" } else { "running" }
        let row: [String: Any] = ["sessionId": Self.sessionID, "name": "Refactor transport layer", "harness": "claude",
                                  "cwd": "~/Development/cmux", "status": status]
        let result: Any
        switch method {
        case "initialize":
            result = ["protocolVersion": 1, "_meta": ["acpmux": ["fullAccess": true]]]
        case "_acpmux/watch", "_acpmux/sessions":
            result = ["sessions": [row]]
        case "_acpmux/attach":
            switch attach {
            case .fails(let code):
                throw LinkError(code: code, message: "write of _acpmux/attach did not finish")
            case .answers(let records), .idle(let records):
                let now = Date().timeIntervalSince1970 * 1000
                let events = records.enumerated().map { index, record in
                    record.merging(["sessionId": Self.sessionID, "seq": index + 1, "at": now - Double(records.count - index) * 1000]) { _, new in new }
                }
                result = ["session": ["sessionId": Self.sessionID, "status": status, "pending": []],
                          "hasMore": false, "lastSeq": records.count, "events": events]
            }
        default:
            result = [String: Any]()
        }
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        continuation.yield(try JSONSerialization.data(withJSONObject: reply))
    }

    /// acpmux writes `records` now: each goes to the chat as its `_acpmux/event`, as it does live.
    func push(_ records: [[String: Any]]) {
        if lastSeq == 0, case .idle(let read) = attach { lastSeq = read.count }
        for record in records {
            lastSeq += 1
            let event = record.merging(["sessionId": Self.sessionID, "seq": lastSeq, "at": Date().timeIntervalSince1970 * 1000]) { _, new in new }
            let note: [String: Any] = ["jsonrpc": "2.0", "method": "_acpmux/event", "params": event]
            if let data = try? JSONSerialization.data(withJSONObject: note) { continuation.yield(data) }
        }
    }

    /// One reader (the hub's connection), as the link's own channel has.
    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async { continuation.finish() }

    /// The person's turn that started background commands, then their ends as acpmux brings them
    /// to the agent once each runs (hub/bg_notify.rs: prompt id `bg-done-<task>`, the notice's
    /// text, provenance and outcome): acknowledged ("Noted."), failed and answered, finished with
    /// its exit not verified, and one still running.
    static var backgroundTurns: [[String: Any]] {
        turn("t1", prompt: ["promptId": "p1", "text": "Run the link bench and both test suites in the background, then tell me what fails."],
             reply: "Started the link bench, the Swift tests and the simulator UI tests in the background. I'll report when they end.")
            + turn("t2", prompt: end("bg-bench-2", "Run the link bench", "Background command finished: scripts/bench/link.sh (exit 0)",
                                     outcome: "finished"), reply: "Noted.")
            + turn("t3", prompt: end("bg-ci-1", "Run the Swift tests", "Background command finished: cmux-ci test -- swift test (exit 1)",
                                     outcome: "failed"),
                   reply: "Two tests fail in `LinkErrorLineTests`: a line lost its capital. I'm fixing `displayLine` now.")
            + turn("t4", prompt: end("bg-ui-3", "Run the simulator UI tests",
                                     "Background command finished: cmux-ci test -- xcodebuild test | tee ui.log (exit 0; this command's exit may not be its own)",
                                     outcome: "unverified"), reply: "Noted.")
            + turn("t5", prompt: end("bg-lint-4", "Lint the Swift sources", "Background command finished: swiftlint (exit 0)", outcome: "finished"),
                   reply: nil, ends: false)
    }

    /// The person's turn that started two background commands, ended: the chat is idle.
    static var idleTurn: [[String: Any]] {
        turn("t1", prompt: ["promptId": "p1", "text": "Run the unit tests and the link bench in the background."],
             reply: "Started the unit tests and the link bench in the background. I'll tell you when they end.")
    }

    /// The two ends as acpmux writes them into the idle chat, one batch of records at a time: the
    /// failed one starts its turn, its answer comes and ends it; then the one whose exit is not
    /// verified, acknowledged.
    static var liveEnds: [[[String: Any]]] {
        let failed = turn("t2", prompt: end("bg-0ba105270c17", "Run the unit tests", "Background command finished: make test (exit 2)",
                                            outcome: "failed"),
                          reply: "Two unit tests fail in `LinkErrorLineTests`: a line lost its capital. I'm fixing `displayLine` now.")
        let unverified = turn("t3", prompt: end("bg-5e1f0c2a", "Run the link bench",
                                                "Background command finished: scripts/bench/link.sh | tee bench.log (exit 0; this command's exit may not be its own)",
                                                outcome: "unverified"), reply: "Noted.")
        return [Array(failed.prefix(2)), Array(failed.dropFirst(2)), Array(unverified.prefix(2)), Array(unverified.dropFirst(2))]
    }

    private static func say(_ text: String, _ id: String) -> [String: Any] {
        ["dir": "in", "kind": "agent_message_chunk", "msg": ["method": "session/update", "params": ["update": [
            "sessionUpdate": "agent_message_chunk", "messageId": id, "content": ["type": "text", "text": text],
        ]]]]
    }

    /// A turn's records: its prompt, its start, the agent's reply, its end.
    private static func turn(_ id: String, prompt: [String: Any], reply: String?, ends: Bool = true) -> [[String: Any]] {
        var records: [[String: Any]] = [["dir": "mux", "kind": "user_message", "msg": prompt.merging(["turnId": id]) { _, new in new }],
                                        ["dir": "mux", "kind": "turn_started", "msg": ["turnId": id]]]
        if let reply { records.append(say(reply, "\(id)-m")) }
        if ends { records.append(["dir": "mux", "kind": "turn_result", "msg": ["turnId": id, "status": "completed"]]) }
        return records
    }

    /// A background command's end as acpmux brings it to the agent (hub/bg_notify.rs).
    private static func end(_ task: String, _ description: String, _ title: String, outcome: String) -> [String: Any] {
        let severity = outcome == "finished" ? "info" : "warn"
        let head = severity == "warn" ? "[notice from acpmux · WARN] \(title)" : "[notice from acpmux] \(title)"
        return ["promptId": "bg-done-\(task)", "text": "\(head)\nTask \(task): \(description)\nthe last lines of its output",
                "_meta": ["provenance": ["kind": "notice", "bgTaskId": task, "bgTaskDescription": description,
                                         "notice": ["sender": "acpmux", "severity": severity, "title": title, "outcome": outcome]]]]
    }

    /// A turn running a background wait, three background commands' ends queued behind it as
    /// acpmux queues them (hub/bg_notify.rs: prompt id `bg-done-<task>`, a notice from acpmux),
    /// and one message the person queued.
    static var backgroundEnds: [[String: Any]] {
        func end(_ task: String, _ title: String, warn: Bool) -> [String: Any] {
            let head = warn ? "[notice from acpmux · WARN] \(title)" : "[notice from acpmux] \(title)"
            var notice: [String: Any] = ["sender": "acpmux", "title": title]
            if warn { notice["severity"] = "warn" }
            return ["dir": "mux", "kind": "queued", "msg": [
                "promptId": "bg-done-\(task)", "text": "\(head)\nexit status and the last lines of output",
                "_meta": ["provenance": ["kind": "notice", "bgTaskId": task, "notice": notice]],
            ]]
        }
        return [
            ["dir": "mux", "kind": "user_message", "msg": [
                "turnId": "t1", "promptId": "p1", "text": "/goal significantly improve transport latency and connection stability across all paths in the iOS app.",
            ]],
            ["dir": "mux", "kind": "turn_started", "msg": ["turnId": "t1"]],
            end("bg-ci-1", "Background command finished: cmux-ci test -- swift test (exit 1)", warn: true),
            end("bg-bench-2", "Background command finished: scripts/bench/link.sh (exit 0)", warn: false),
            end("bg-ci-3", "Background command finished: cmux-ci test -- xcodebuild test (exit 65)", warn: true),
            ["dir": "mux", "kind": "queued", "msg": ["promptId": "p2", "text": "Then open a PR with the numbers.", "position": 3]],
        ]
    }
}
#endif
