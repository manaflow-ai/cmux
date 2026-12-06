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
/// Only the live code reads the bytes; the scene makes nothing else up.
extension DemoDriver {
    nonisolated static let linkNoticeNames: Set<String> = ["agent-link-timeout", "agent-link-offline", "agent-bg-done",
                                                                     "agent-bg-done-ran"]

    func linkNotice(_ name: String) async {
        let attach: DemoAcpmuxChannel.Attach = switch name {
        case "agent-link-timeout": .fails("timeout")
        case "agent-link-offline": .fails("offline")
        case "agent-bg-done-ran": .answers(DemoAcpmuxChannel.backgroundTurns)
        default: .answers(DemoAcpmuxChannel.backgroundEnds)
        }
        let hub = AcpmuxHub()
        Self.linkNoticeHub = hub
        await hub.bind(DemoAcpmuxChannel(attach: attach))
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
    }

    let id: UInt32 = 1
    private let attach: Attach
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
        let row: [String: Any] = ["sessionId": Self.sessionID, "name": "Refactor transport layer", "harness": "claude",
                                  "cwd": "~/Development/cmux", "status": "running"]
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
            case .answers(let records):
                let now = Date().timeIntervalSince1970 * 1000
                let events = records.enumerated().map { index, record in
                    record.merging(["sessionId": Self.sessionID, "seq": index + 1, "at": now - Double(records.count - index) * 1000]) { _, new in new }
                }
                result = ["session": ["sessionId": Self.sessionID, "status": "running", "pending": []],
                          "hasMore": false, "lastSeq": records.count, "events": events]
            }
        default:
            result = [String: Any]()
        }
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        continuation.yield(try JSONSerialization.data(withJSONObject: reply))
    }

    /// One reader (the hub's connection), as the link's own channel has.
    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async { continuation.finish() }

    /// The person's turn that started background commands, then their ends as acpmux brings them
    /// to the agent once each runs (hub/bg_notify.rs: prompt id `bg-done-<task>`, the notice's
    /// text, provenance and outcome): acknowledged ("Noted."), failed and answered, finished with
    /// its exit not verified, and one still running.
    static var backgroundTurns: [[String: Any]] {
        func say(_ text: String, _ id: String) -> [String: Any] {
            ["dir": "in", "kind": "agent_message_chunk", "msg": ["method": "session/update", "params": ["update": [
                "sessionUpdate": "agent_message_chunk", "messageId": id, "content": ["type": "text", "text": text],
            ]]]]
        }
        func turn(_ id: String, prompt: [String: Any], reply: String?, ends: Bool = true) -> [[String: Any]] {
            var records: [[String: Any]] = [["dir": "mux", "kind": "user_message", "msg": prompt.merging(["turnId": id]) { _, new in new }],
                                            ["dir": "mux", "kind": "turn_started", "msg": ["turnId": id]]]
            if let reply { records.append(say(reply, "\(id)-m")) }
            if ends { records.append(["dir": "mux", "kind": "turn_result", "msg": ["turnId": id, "status": "completed"]]) }
            return records
        }
        func end(_ task: String, _ description: String, _ title: String, outcome: String) -> [String: Any] {
            let severity = outcome == "finished" ? "info" : "warn"
            let head = severity == "warn" ? "[notice from acpmux · WARN] \(title)" : "[notice from acpmux] \(title)"
            return ["promptId": "bg-done-\(task)", "text": "\(head)\nTask \(task): \(description)\nthe last lines of its output",
                    "_meta": ["provenance": ["kind": "notice", "bgTaskId": task, "bgTaskDescription": description,
                                             "notice": ["sender": "acpmux", "severity": severity, "title": title, "outcome": outcome]]]]
        }
        return turn("t1", prompt: ["promptId": "p1", "text": "Run the link bench and both test suites in the background, then tell me what fails."],
                    reply: "Started the link bench, the Swift tests and the simulator UI tests in the background. I'll report when they end.")
            + turn("t2", prompt: end("bg-bench-2", "Run the link bench", "Background command finished: scripts/bench/link.sh (exit 0)",
                                     outcome: "finished"), reply: "Noted.")
            + turn("t3", prompt: end("bg-ci-1", "Run the Swift tests", "Background command finished: cmux-ci test -- swift test (exit 1)",
                                     outcome: "failed"),
                   reply: "Two tests fail in `LinkErrorLineTests`: the offline line lost its capital. I'm fixing `displayLine` now.")
            + turn("t4", prompt: end("bg-ui-3", "Run the simulator UI tests",
                                     "Background command finished: cmux-ci test -- xcodebuild test | tee ui.log (exit 0; this command's exit may not be its own)",
                                     outcome: "unverified"), reply: "Noted.")
            + turn("t5", prompt: end("bg-lint-4", "Lint the Swift sources", "Background command finished: swiftlint (exit 0)", outcome: "finished"),
                   reply: nil, ends: false)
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
