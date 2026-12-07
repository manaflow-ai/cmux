// DEBUG and Demo builds only: the stress fleet's Mac, on the phone, over acpmux's protocol.
#if DEBUG
import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// A Mac's acpmux for the stress fleet's chats (``StressMockFleet``), run on the phone itself.
///
/// It is the far end of a ``LinkChannel``: a real ``AcpmuxHub`` binds to it, and the chats are
/// the hub's ``AcpmuxSessionSource``s, mapped by the same records code into the same
/// ``AgentChatStore`` and views as a paired Mac's. Only the bytes on the channel are made here:
/// the replies acpmux gives (`initialize`, `_acpmux/watch`, `_acpmux/attach`, `_acpmux/events`,
/// `session/prompt`, `_acpmux/permission_respond`) and the notices it pushes (`_acpmux/event`,
/// `_acpmux/session_changed`, `_acpmux/permission_pending`).
///
/// The chats' records are Codex turns as acpmux journals them (``StressCodexTurns``: the Rust
/// `cmux-mock-codex` through acpmux's own Codex bridge, recorded by its `acpmux_records` test):
/// `user_message`, `turn_started`, the bridge's `session/update`s, `permission_request` and
/// `permission_decision`, `turn_result`. Turns start by themselves while a chat is open, and on a
/// message sent from the chat; an approval waits for the person's answer.
public actor StressCodexMac {
    /// One recorded turn: its records up to the approval (all of them when it asks none), and
    /// what follows the approval allowed or declined.
    struct Turn: Sendable {
        var prompt: String
        var records: [JSONValue]
        var result: JSONValue
        var afterAllow: Tail?
        var afterDecline: Tail?
        var asks: Bool { afterAllow != nil }
    }

    struct Tail: Sendable {
        var records: [JSONValue]
        var result: JSONValue
    }

    /// One chat: the journal acpmux keeps for it.
    struct Session {
        var id: String
        var tabID: String
        var name: String
        var title: String
        var cwd: String
        var asksFirst: Bool
        var records: [JSONValue] = []
        var seq = 0
        var status = "idle"
        var ask: Ask?
        var turn: Task<Void, Never>?
        var auto: Task<Void, Never>?
        var queue: [(text: String, promptID: String, reply: JSONValue)] = []
        var lastTurn: JSONValue = .null
        var lastPrompt: String?
        var updatedAt = Date().timeIntervalSince1970 * 1000
    }

    struct Ask {
        var permissionID: String
        var answer: CheckedContinuation<String?, Never>
    }

    /// How a chat's turns change its list row (the Mac's tree reports its agent the same way).
    public enum Activity: Sendable { case opened, working, waiting, idle }

    let turns: [Turn]
    /// The folder the recorded turns worked in: each chat's own folder takes its place.
    let recordedCwd: String
    private let speed: Double
    private let report: @Sendable (String, Activity) async -> Void
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    private var outbox: AsyncStream<Data>.Continuation?
    private var rng = StressRandom(seed: 7)
    private var turnCount = 0
    /// Bumped by each seed: a turn of the last seed's chats stops writing.
    private var generation = 0
    /// Chats that run turns by themselves: the last few opened.
    private var running: [String] = []
    static let autoChats = 4

    init(turns: [Turn], recordedCwd: String, speed: Double = 1,
         report: @escaping @Sendable (String, Activity) async -> Void = { _, _ in }) {
        self.turns = turns
        self.recordedCwd = recordedCwd
        self.speed = max(speed, 0.05)
        self.report = report
    }

    /// The Mac with the recorded turns (``StressCodexTurns``).
    public static func recorded(speed: Double = 1, report: @escaping @Sendable (String, Activity) async -> Void = { _, _ in }) -> StressCodexMac {
        let doc = StressCodexTurns.document
        return StressCodexMac(turns: Self.turns(doc), recordedCwd: doc["cwd"]?.stringValue ?? "", speed: speed, report: report)
    }

    static func turns(_ doc: JSONValue) -> [Turn] {
        func tail(_ value: JSONValue?) -> Tail? {
            guard let value, let records = value["records"]?.arrayValue else { return nil }
            return Tail(records: records, result: value["result"] ?? .null)
        }
        return (doc["turns"]?.arrayValue ?? []).map { turn in
            Turn(prompt: turn["prompt"]?.stringValue ?? "", records: turn["records"]?.arrayValue ?? [],
                 result: turn["result"] ?? .null, afterAllow: tail(turn["afterAllow"]), afterDecline: tail(turn["afterDecline"]))
        }
    }

    // MARK: The chats

    /// The chats of `rows`' seeded tabs (replacing the last seed's): what `_acpmux/watch` lists.
    public func setSessions(_ rows: [Workspace]) {
        for session in sessions.values {
            session.turn?.cancel()
            session.auto?.cancel()
            session.ask?.answer.resume(returning: nil)
        }
        generation += 1
        sessions = [:]
        order = []
        running = []
        for row in rows {
            for tab in row.tabs {
                guard let id = StressMockPlan.sessionID(forTab: tab.id) else { continue }
                let cwd = row.directory.hasPrefix("~") ? "/Users/me" + row.directory.dropFirst() : row.directory
                sessions[id] = Session(id: id, tabID: tab.id, name: "codex-\(order.count + 1)",
                                       title: tab.subtitle ?? "", cwd: cwd, asksFirst: tab.agentStatus == .waiting)
                order.append(id)
            }
        }
    }

    /// A new channel to this Mac (a hub binds it); the last one stops getting notices.
    public nonisolated func channel() -> StressCodexChannel { StressCodexChannel(mac: self) }

    func attach(_ outbox: AsyncStream<Data>.Continuation?) {
        self.outbox?.finish()
        self.outbox = outbox
    }

    // MARK: Requests

    func receive(_ data: Data) async {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: data),
              let method = message["method"]?.stringValue else { return }
        let id = message["id"]
        let params = message["params"] ?? .object([:])
        let sessionID = params["sessionId"]?.stringValue ?? ""
        switch method {
        case "initialize":
            reply(id, .object([
                "protocolVersion": .number(1),
                "agentCapabilities": .object(["loadSession": .bool(true)]),
                "_meta": .object(["acpmux": .object(["fullAccess": .bool(true)])]),
            ]))
        case "_acpmux/watch", "_acpmux/sessions":
            reply(id, .object(["sessions": .array(order.compactMap { sessions[$0].map(row) })]))
        case "_acpmux/attach":
            guard sessions[sessionID] != nil else { return fail(id, "no session \(sessionID)") }
            if sessions[sessionID]?.records.isEmpty == true { writeHistory(sessionID) }
            let page = self.page(sessionID, params)
            let session = sessions[sessionID]!
            reply(id, .object([
                "session": .object(["sessionId": .string(sessionID), "status": .string(session.status), "pending": .array([])]),
                "hasMore": .bool(false),
                "lastSeq": .number(Double(session.seq)),
                "events": .array(page),
            ]))
            await opened(sessionID)
        case "_acpmux/events":
            reply(id, .object(["events": .array(page(sessionID, params)), "hasMore": .bool(false)]))
        case "session/prompt":
            guard sessions[sessionID] != nil else { return fail(id, "no session \(sessionID)") }
            let text = (params["prompt"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            let promptID = params["_meta"]?["acpmux"]?["promptId"]?.stringValue ?? UUID().uuidString.lowercased()
            sessions[sessionID]?.queue.append((text, promptID, id ?? .null))
            startNext(sessionID)
        case "session/cancel":
            sessions[sessionID]?.ask?.answer.resume(returning: nil)
            sessions[sessionID]?.ask = nil
            sessions[sessionID]?.turn?.cancel()
        case "_acpmux/permission_respond":
            let permissionID = params["permissionId"]?.stringValue
            guard let ask = sessions[sessionID]?.ask, ask.permissionID == permissionID else {
                return fail(id, "no open permission request \(permissionID ?? "")")
            }
            sessions[sessionID]?.ask = nil
            ask.answer.resume(returning: params["optionId"]?.stringValue)
            reply(id, .object([:]))
        default:
            reply(id, .object([:]))
        }
    }

    /// The records a page asks for: after `afterSeq`, before `beforeSeq`, of `kinds`.
    private func page(_ sessionID: String, _ params: JSONValue) -> [JSONValue] {
        let after = Int(params["afterSeq"]?.numberValue ?? 0)
        let before = params["beforeSeq"]?.numberValue.map { Int($0) } ?? .max
        let kinds = params["kinds"]?.arrayValue.map { Set($0.compactMap(\.stringValue)) }
        return (sessions[sessionID]?.records ?? []).filter { record in
            let seq = Int(record["seq"]?.numberValue ?? 0)
            guard seq > after, seq < before else { return false }
            // A group (acpmux `hub/paging.rs` `EventFilter`) holds every record this Mac writes:
            // all of them are a chat transcript's.
            guard let kinds, !kinds.isEmpty, kinds.isDisjoint(with: ["transcript", "all", "mux", "wire"]) else { return true }
            return kinds.contains(record["kind"]?.stringValue ?? "")
        }
    }

    /// A chat opened: it runs turns by itself (the newest few do), and one waiting on an
    /// approval in the list asks it now.
    private func opened(_ sessionID: String) async {
        guard let session = sessions[sessionID] else { return }
        await report(session.tabID, .opened)
        running.removeAll { $0 == sessionID }
        running.append(sessionID)
        while running.count > Self.autoChats {
            let old = running.removeFirst()
            sessions[old]?.auto?.cancel()
            sessions[old]?.auto = nil
        }
        // The ask a waiting row opens on: one whose allowed turn runs to its end, so Allow shows
        // the rest of the turn (a turn that fails after its approval still comes by itself).
        let ask = turns.first { $0.asks && $0.afterAllow?.result["status"]?.stringValue == "completed" }
            ?? turns.first(where: \.asks)
        if session.asksFirst, session.turn == nil, let turn = ask {
            sessions[sessionID]?.asksFirst = false
            start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
        }
        guard sessions[sessionID]?.auto == nil else { return }
        let speed = self.speed
        sessions[sessionID]?.auto = Task { [weak self] in
            while !Task.isCancelled {
                let wait = Double.random(in: 4...12) / speed
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                await self?.autoTurn(sessionID)
            }
        }
    }

    private func autoTurn(_ sessionID: String) {
        guard let session = sessions[sessionID], session.turn == nil, session.queue.isEmpty, session.ask == nil,
              !turns.isEmpty else { return }
        let turn = turns[rng.below(turns.count)]
        start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
    }

    private func startNext(_ sessionID: String) {
        guard sessions[sessionID]?.turn == nil, let next = sessions[sessionID]?.queue.first, !turns.isEmpty else { return }
        sessions[sessionID]?.queue.removeFirst()
        // A person's message gets any turn; failures are rarer than in the mock's own mix.
        var turn = turns[rng.below(turns.count)]
        if turn.result["status"]?.stringValue == "failed", rng.chance(60) { turn = turns[rng.below(turns.count)] }
        start(turn, text: next.text, promptID: next.promptID, reply: next.reply, in: sessionID)
    }

    private func start(_ turn: Turn, text: String, promptID: String?, reply: JSONValue?, in sessionID: String) {
        turnCount += 1
        let turnID = UUID().uuidString.lowercased()
        let tag = "t\(turnCount)"
        sessions[sessionID]?.turn = Task { [weak self] in
            await self?.run(turn, turnID: turnID, tag: tag, text: text, promptID: promptID ?? turnID, reply: reply, in: sessionID)
        }
    }

    // MARK: A turn

    private func run(_ turn: Turn, turnID: String, tag: String, text: String, promptID: String,
                     reply replyID: JSONValue?, in sessionID: String) async {
        guard let session = sessions[sessionID] else { return }
        let cwd = session.cwd
        let generation = self.generation
        sessions[sessionID]?.lastPrompt = text
        append(sessionID, "mux", "user_message", .object([
            "turnId": .string(turnID), "text": .string(text), "promptId": .string(promptID),
        ]))
        append(sessionID, "mux", "turn_started", .object(["turnId": .string(turnID)]))
        await setStatus(sessionID, "running", kind: "turn_started")
        var result = turn.result
        var cancelled = false
        records: for record in turn.records {
            do { try await Task.sleep(for: pause(record)) } catch { cancelled = true; break }
            guard generation == self.generation else { return }
            let record = localize(record, tag: tag, cwd: cwd, sessionID: sessionID)
            guard record["kind"]?.stringValue == "permission_request" else {
                append(sessionID, record)
                continue
            }
            let permissionID = record["msg"]?["permissionId"]?.stringValue ?? tag
            let request = record["msg"]?["request"] ?? .null
            append(sessionID, record)
            push("_acpmux/permission_pending", .object([
                "sessionId": .string(sessionID), "permissionId": .string(permissionID),
                "request": request, "seq": .number(Double(sessions[sessionID]?.seq ?? 0)),
            ]))
            await setStatus(sessionID, "waiting", kind: "permission_request", pending: 1)
            let option: String? = await withCheckedContinuation { answer in
                if Task.isCancelled || sessions[sessionID] == nil { answer.resume(returning: nil); return }
                sessions[sessionID]?.ask = Ask(permissionID: permissionID, answer: answer)
            }
            guard generation == self.generation else { return }
            guard let option, !Task.isCancelled else {
                append(sessionID, "mux", "permission_decision", .object([
                    "permissionId": .string(permissionID), "outcome": .object(["outcome": .string("cancelled")]),
                ]))
                cancelled = true
                break records
            }
            let kind = (request["options"]?.arrayValue ?? []).first { $0["optionId"]?.stringValue == option }?["kind"]?.stringValue ?? ""
            let tail = (kind.hasPrefix("allow") ? turn.afterAllow : turn.afterDecline) ?? Tail(records: [], result: turn.result)
            result = tail.result
            await setStatus(sessionID, "running", kind: "permission_decision")
            for (index, after) in tail.records.enumerated() {
                if index > 0 {
                    do { try await Task.sleep(for: pause(after)) } catch { cancelled = true; break records }
                    guard generation == self.generation else { return }
                }
                var after = localize(after, tag: tag, cwd: cwd, sessionID: sessionID)
                if after["kind"]?.stringValue == "permission_decision" {
                    after = .object(["dir": .string("mux"), "kind": .string("permission_decision"), "msg": .object([
                        "permissionId": .string(permissionID),
                        "outcome": .object(["outcome": .string("selected"), "optionId": .string(option)]),
                    ])])
                }
                append(sessionID, after)
            }
            break records
        }
        guard generation == self.generation else { return }
        let status = cancelled ? "cancelled" : (result["status"]?.stringValue ?? "completed")
        var end: [String: JSONValue] = ["turnId": .string(turnID), "status": .string(status)]
        if status == "failed", let error = result["errorText"], error != .null { end["errorText"] = error }
        append(sessionID, "mux", "turn_result", .object(end))
        var last = end
        last["endedAt"] = .number(Date().timeIntervalSince1970 * 1000)
        sessions[sessionID]?.lastTurn = .object(last)
        sessions[sessionID]?.turn = nil
        sessions[sessionID]?.ask = nil
        await setStatus(sessionID, "idle", kind: "turn_result")
        if let replyID, replyID != .null {
            reply(replyID, .object(["stopReason": .string(cancelled ? "cancelled" : "end_turn")]))
        }
        startNext(sessionID)
    }

    /// How long acpmux took to relay `record`, about: streamed text quickly, a tool's run longer.
    private func pause(_ record: JSONValue) -> Duration {
        let ms: ClosedRange<Double> = switch record["kind"]?.stringValue {
        case "agent_message_chunk", "agent_thought_chunk": 25...80
        case "tool_call": 250...600
        case "tool_call_update": 300...1100
        case "plan": 150...350
        case "permission_request", "permission_decision": 0...0
        default: 60...150
        }
        return .milliseconds(Int(Double.random(in: ms) / speed))
    }

    /// `record` as this chat's: its folder, its session, and ids of its own turn (a tool call's,
    /// an approval's), as two turns of one chat never share them.
    private func localize(_ value: JSONValue, tag: String, cwd: String, sessionID: String, key: String? = nil) -> JSONValue {
        switch value {
        case .string(let text):
            switch key {
            case "toolCallId", "permissionId": return .string("\(tag)-\(text)")
            case "sessionId": return .string(sessionID)
            default: return recordedCwd.isEmpty ? value : .string(text.replacingOccurrences(of: recordedCwd, with: cwd))
            }
        case .array(let items):
            return .array(items.map { localize($0, tag: tag, cwd: cwd, sessionID: sessionID) })
        case .object(let fields):
            return .object(fields.reduce(into: [:]) { out, field in
                out[field.key] = localize(field.value, tag: tag, cwd: cwd, sessionID: sessionID, key: field.key)
            })
        default:
            return value
        }
    }

    /// A first open: the chat has two earlier turns (finished, never asking).
    private func writeHistory(_ sessionID: String) {
        guard let session = sessions[sessionID] else { return }
        let finished = turns.filter { !$0.asks && $0.result["status"]?.stringValue == "completed" }
        guard !finished.isEmpty else { return }
        var at = Date().addingTimeInterval(-3600).timeIntervalSince1970 * 1000
        for index in 0..<2 {
            turnCount += 1
            let turn = finished[rng.below(finished.count)]
            let turnID = UUID().uuidString.lowercased()
            let text = index == 0 && !session.title.isEmpty ? session.title : turn.prompt
            append(sessionID, "mux", "user_message", .object(["turnId": .string(turnID), "text": .string(text), "promptId": .string(turnID)]), at: at, notify: false)
            append(sessionID, "mux", "turn_started", .object(["turnId": .string(turnID)]), at: at, notify: false)
            for record in turn.records {
                at += 400
                append(sessionID, localize(record, tag: "t\(turnCount)", cwd: session.cwd, sessionID: sessionID), at: at, notify: false)
            }
            append(sessionID, "mux", "turn_result", .object(["turnId": .string(turnID), "status": .string("completed")]), at: at, notify: false)
            at += 600_000
            sessions[sessionID]?.lastPrompt = text
        }
    }

    // MARK: The journal and the wire

    private func append(_ sessionID: String, _ dir: String, _ kind: String, _ msg: JSONValue, at: Double? = nil, notify: Bool = true) {
        append(sessionID, .object(["dir": .string(dir), "kind": .string(kind), "msg": msg]), at: at, notify: notify)
    }

    /// Journals `record` with the chat's next seq and pushes it as `_acpmux/event`.
    private func append(_ sessionID: String, _ record: JSONValue, at: Double? = nil, notify: Bool = true) {
        guard var session = sessions[sessionID], case .object(var fields) = record else { return }
        session.seq += 1
        fields["seq"] = .number(Double(session.seq))
        fields["at"] = .number(at ?? Date().timeIntervalSince1970 * 1000)
        let stamped = JSONValue.object(fields)
        session.records.append(stamped)
        session.updatedAt = at ?? Date().timeIntervalSince1970 * 1000
        sessions[sessionID] = session
        guard notify else { return }
        fields["sessionId"] = .string(sessionID)
        push("_acpmux/event", .object(fields))
    }

    private func setStatus(_ sessionID: String, _ status: String, kind: String, pending: Int = 0) async {
        guard var session = sessions[sessionID] else { return }
        session.status = status
        sessions[sessionID] = session
        var changed = row(session)
        if case .object(var fields) = changed {
            fields["pendingPermissions"] = .number(Double(pending))
            changed = .object(fields)
        }
        push("_acpmux/session_changed", .object([
            "session": changed, "kind": .string(kind), "seq": .number(Double(session.seq)),
        ]))
        let activity: Activity = switch status {
        case "running": .working
        case "waiting": .waiting
        default: .idle
        }
        await report(session.tabID, activity)
    }

    /// A chat as `_acpmux/watch` lists it.
    private func row(_ session: Session) -> JSONValue {
        var fields: [String: JSONValue] = [
            "sessionId": .string(session.id), "name": .string(session.name), "harness": .string("codex"),
            "cwd": .string(session.cwd), "status": .string(session.status),
            "pendingPermissions": .number(session.ask == nil ? 0 : 1), "lastSeq": .number(Double(session.seq)),
            "updatedAt": .number(session.updatedAt),
        ]
        if !session.title.isEmpty {
            fields["title"] = .string(session.title)
            fields["titleSource"] = .string("prompt")
        }
        if let prompt = session.lastPrompt { fields["lastPrompt"] = .string(prompt) }
        if session.lastTurn != .null { fields["lastTurn"] = session.lastTurn }
        return .object(fields)
    }

    private func reply(_ id: JSONValue?, _ result: JSONValue) {
        guard let id, id != .null else { return }
        send(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
    }

    private func fail(_ id: JSONValue?, _ message: String) {
        guard let id, id != .null else { return }
        send(.object(["jsonrpc": .string("2.0"), "id": id,
                      "error": .object(["code": .number(-32602), "message": .string(message)])]))
    }

    private func push(_ method: String, _ params: JSONValue) {
        send(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": params]))
    }

    private func send(_ message: JSONValue) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        outbox?.yield(data)
    }
}

/// The channel between a hub and ``StressCodexMac``: what the hub sends is the Mac's request, and
/// what the Mac sends (replies and notices) is the hub's next message.
public final class StressCodexChannel: LinkChannel, @unchecked Sendable {
    public let id: UInt32 = 1
    private let mac: StressCodexMac
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator
    private var connected = false

    init(mac: StressCodexMac) {
        self.mac = mac
        (stream, continuation) = AsyncStream.makeStream()
        iterator = stream.makeAsyncIterator()
    }

    public func send(_ data: Data) async throws {
        if !connected {
            connected = true
            await mac.attach(continuation)
        }
        await mac.receive(data)
    }

    public func receive() async throws -> Data? { await iterator.next() }

    public func close(code: String, reason: String) async { continuation.finish() }
}

#if os(iOS)
/// Puts the stress fleet's chats on ``StressCodexMac``: each seed lists its rows' chats there,
/// binds a hub to it, and opens a seeded tab's chat as that hub's session, as `LiveCoordinator`
/// opens a paired Mac's. Every other tab opens as it did.
@MainActor
public enum StressCodexLink {
    private static var mac: StressCodexMac?
    private static var hub: AcpmuxHub?
    /// Builds the stress Mac at the first seed (`install`).
    private static var makeMac: (() -> StressCodexMac)?

    /// Once at launch, before any seed (DEBUG and Demo builds). The stress Mac, and the decoding of its
    /// recorded turns (``StressCodexTurns``), wait for the first seed: decoded here, on the main thread,
    /// they held every launch's first frames of Home 25 to 35 ms, a sign-in's included, with no
    /// stress fleet asked for (T48's main-thread stacks).
    public static func install(fleet: StressMockFleet = .shared, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard makeMac == nil else { return }
        let speed = environment["CMUX_MOBILE_STRESS_MOCK_SPEED"].flatMap(Double.init) ?? 1
        makeMac = {
            StressCodexMac.recorded(speed: speed) { tabID, activity in
                await MainActor.run {
                    switch activity {
                    case .opened: fleet.chatDriven.insert(tabID)
                    case .working: fleet.chatStatus(tabID: tabID, status: .working)
                    case .waiting: fleet.chatStatus(tabID: tabID, status: .waiting)
                    case .idle: fleet.chatStatus(tabID: tabID, status: nil)
                    }
                }
            }
        }
        fleet.onSeed = { rows in Task { @MainActor in await seeded(rows) } }
    }

    private static func seeded(_ rows: [Workspace]) async {
        // Nothing seeded yet and nothing to seed: no stress Mac to build.
        guard mac != nil || !rows.isEmpty, let mac = mac ?? makeMac?() else { return }
        self.mac = mac
        await mac.setSessions(rows)
        for row in rows {
            for tab in row.tabs { AgentSessionDirectory.shared.invalidate(id: tab.id, macID: row.macID) }
        }
        guard !rows.isEmpty else {
            await hub?.bind(nil)
            hub = nil
            return
        }
        // Wrapped again on each seed: a coordinator that started since replaced the opener.
        let base = AgentSessionDirectory.shared.makeSource
        AgentSessionDirectory.shared.makeSource = { summary in
            if let session = StressMockPlan.sessionID(forTab: summary.id), let hub = StressCodexLink.hub {
                return hub.source(sessionID: session, summary: summary)
            }
            return base(summary)
        }
        let hub = AcpmuxHub()
        self.hub = hub
        await hub.bind(mac.channel())
    }
}
#endif
#endif
