#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// `-cmux-mobile-demo agent-refused-*`: a Mac that refuses this iPhone's agent chat, with the
/// reason in `CMUX_MOBILE_REFUSAL` (MacRefusalCopyUITests). Only the live code reads the Mac's
/// bytes, so a frame shows what the phone says:
/// - `agent-refused-start`: an agent tab no one sent a message in, on "MacBook Pro"; its
///   `agent-session-start` answers the refusal every time (``DemoMacRefusals/startReply(_:)``),
///   read by the app-tab start's own quiet retry and reading (``DemoMacRefusals/start(answering:mac:)``).
/// - `agent-refused-chat`: an idle chat with one turn, read by a real ``AcpmuxHub`` from an in-app
///   acpmux channel (``DemoRefusingMac``) that names its reasons in `initialize` and refuses the
///   next `session/prompt` with the reason. The hub's channel recovery (``AcpmuxHub/onStall``)
///   opens a fresh channel, which takes the message, after a few seconds, so what the chat shows
///   while it waits can be pictured.
extension DemoDriver {
    nonisolated static let macRefusalNames: Set<String> = ["agent-refused-start", "agent-refused-chat"]

    func macRefusal(_ name: String) async {
        let reason = ProcessInfo.processInfo.environment["CMUX_MOBILE_REFUSAL"] ?? "daemon.updating"
        let mac = "MacBook Pro"
        guard name == "agent-refused-chat" else {
            let reply = DemoMacRefusals.startReply(reason)
            AgentSessionDirectory.shared.makeSource = { summary in
                var summary = summary
                summary.status = .idle
                summary.macName = mac
                let hooks = StartOnSendAgentSource.Hooks(
                    startWith: { _, _ in try await DemoMacRefusals.start(answering: reply, mac: mac) },
                    sessionSource: { _ in nil },
                    waitForMac: { true })
                return StartOnSendAgentSource(summary: summary, macName: mac, supported: true, hooks: hooks)
            }
            shell.tab = .chief
            shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
            return
        }
        let hub = AcpmuxHub()
        Self.macRefusalHub = hub
        let refusing = DemoRefusingMac()
        await hub.bind(refusing.channel(refusing: reason))
        // As the live app's recovery (LiveCoordinator `recoverAcpmuxChannel`): the refused channel
        // goes, and a fresh one comes once the link opens it.
        hub.onStall = { [weak hub] in
            guard let hub else { return }
            await hub.bind(nil)
            try? await Task.sleep(for: .seconds(3))
            await hub.bind(refusing.channel(refusing: nil))
        }
        AgentSessionDirectory.shared.makeSource = { summary in
            var summary = summary
            summary.macName = mac
            return hub.source(sessionID: DemoRefusingMac.sessionID, summary: summary)
        }
        // The tab's draft outlives the app (ComposerDraftStore): a refusal that gave the message
        // back in an earlier launch leaves it there, so the scene starts with an empty composer.
        if let macID = shell.store.workspace(id: "ws-cmux")?.macID {
            ComposerDraftStore.shared.clear(ComposerDraftStore.key(macID: macID, tabID: "t-claude"))
        }
        shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
    }

    /// The scene's hub, kept for the life of the app (the directory's sources hold it weakly).
    @MainActor static var macRefusalHub: AcpmuxHub?
}

/// The Mac's acpmux for `agent-refused-chat`: one idle chat with one turn. Each channel names the
/// Mac's reasons in `initialize` (a current Mac), answers the reads, and either refuses every
/// `session/prompt` with its reason or runs it as a turn the agent answers.
final class DemoRefusingMac: @unchecked Sendable {
    static let sessionID = "demo-mac-refusal"
    private let lock = NSLock()
    /// The session's log, every channel's (`{dir, kind, msg}`, seq is its place), under ``lock``.
    private var log: [[String: Any]] = [
        ["dir": "mux", "kind": "user_message", "msg": ["promptId": "p1", "turnId": "t1", "text": "Run the link tests."]],
        ["dir": "mux", "kind": "turn_started", "msg": ["turnId": "t1"]],
        ["dir": "in", "kind": "agent_message_chunk", "msg": ["method": "session/update", "params": ["update": [
            "sessionUpdate": "agent_message_chunk", "messageId": "t1-m",
            "content": ["type": "text", "text": "All 42 link tests pass."],
        ]]]],
        ["dir": "mux", "kind": "turn_result", "msg": ["turnId": "t1", "status": "completed"]],
    ]

    func channel(refusing reason: String?) -> DemoRefusingChannel { DemoRefusingChannel(mac: self, refusing: reason) }

    /// The log's records from seq 1, each with its session, seq and time.
    var events: [[String: Any]] {
        let log = lock.withLock { self.log }
        let now = Date().timeIntervalSince1970 * 1000
        return log.enumerated().map { index, record in
            record.merging(["sessionId": Self.sessionID, "seq": index + 1, "at": now - Double(log.count - index) * 1000]) { _, new in new }
        }
    }

    /// Runs the person's message as a turn: its records, appended to the log, as `_acpmux/event`s.
    func run(text: String, promptID: String) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        let turn = "t\(log.filter { $0["kind"] as? String == "user_message" }.count + 1)"
        let records: [[String: Any]] = [
            ["dir": "mux", "kind": "user_message", "msg": ["promptId": promptID, "turnId": turn, "text": text]],
            ["dir": "mux", "kind": "turn_started", "msg": ["turnId": turn]],
            ["dir": "in", "kind": "agent_message_chunk", "msg": ["method": "session/update", "params": ["update": [
                "sessionUpdate": "agent_message_chunk", "messageId": "\(turn)-m",
                "content": ["type": "text", "text": "Done on the fresh channel."],
            ]]]],
            ["dir": "mux", "kind": "turn_result", "msg": ["turnId": turn, "status": "completed"]],
        ]
        return records.compactMap { record in
            log.append(record)
            let event = record.merging(["sessionId": Self.sessionID, "seq": log.count, "at": Date().timeIntervalSince1970 * 1000]) { _, new in new }
            return try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "_acpmux/event", "params": event])
        }
    }
}

/// One acpmux channel of ``DemoRefusingMac``.
final class DemoRefusingChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 2
    private let mac: DemoRefusingMac
    /// The reason this channel refuses every message with (nil: it takes them).
    private let reason: String?
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(mac: DemoRefusingMac, refusing reason: String?) {
        self.mac = mac
        self.reason = reason
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String, let id = object["id"] else { return }
        let row: [String: Any] = ["sessionId": DemoRefusingMac.sessionID, "name": "Fix the link tests", "harness": "claude",
                                  "cwd": "~/Development/cmux", "status": "idle"]
        let result: Any
        switch method {
        case "initialize":
            result = ["protocolVersion": 1, "_meta": ["acpmux": [
                "fullAccess": true, "reasons": ["device.replaced", "device.pending", "device.full_access_changed"],
            ]]]
        case "_acpmux/watch", "_acpmux/sessions":
            result = ["sessions": [row]]
        case "_acpmux/attach":
            let events = mac.events
            result = ["session": ["sessionId": DemoRefusingMac.sessionID, "status": "idle", "pending": []],
                      "hasMore": false, "lastSeq": events.count, "events": events]
        case "session/prompt":
            if let reason {
                let refusal: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": [
                    "code": -32003, "message": DemoMacRefusals.english(reason), "data": ["reason": reason],
                ]]
                continuation.yield(try JSONSerialization.data(withJSONObject: refusal))
                return
            }
            let params = object["params"] as? [String: Any]
            let text = ((params?["prompt"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            let promptID = ((params?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["promptId"] as? String ?? ""
            for event in mac.run(text: text, promptID: promptID) { continuation.yield(event) }
            result = ["stopReason": "end_turn"]
        default:
            result = [String: Any]()
        }
        continuation.yield(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]))
    }

    /// One reader (the hub's connection), as the link's own channel has.
    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async { continuation.finish() }
}
#endif
