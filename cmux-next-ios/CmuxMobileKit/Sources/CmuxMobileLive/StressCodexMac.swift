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
        /// Images the prompt sent (`user_message.images`; an event turn's: `StressCodexEvents`).
        var promptImages: [JSONValue] = []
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
        /// Each record's size as JSON, beside `records`: a page's `maxBytes` counts them.
        var sizes: [Int] = []
        /// Turns this chat ran live (a fixed-seed run names them by this count).
        var liveTurns = 0
        /// Turns in `records` (`turn_started`): the row's `turnCount`, as acpmux lists a chat.
        var turnsBegun = 0
        /// The turn that runs now: a message steered in goes into it.
        var runningTurnID: String?
        /// The answers the last `_acpmux/permission_respond` carried (a question's).
        var lastAnswers: JSONValue?
    }

    /// Whether opened chats run turns by themselves (`CMUX_MOBILE_STRESS_STREAM`).
    public enum Stream: Sendable, Equatable {
        /// As the stress fleet runs: a turn every 4 to 12 s in the last few chats opened.
        case normal
        /// No turn starts by itself (`0`).
        case off
        /// One turn after another, none that asks for an approval (`1`).
        case continuous
        /// One long answer after another (`long`): headings, lists, code, a table and quotes in one
        /// message, 40 tokens a second for 8 s and then 150 a second (the chat scroll bench's
        /// `longstream` pass; a reader scrolling beside a fast answer).
        case long
        /// One answer whose blocks are giant (`giant`): a 20 KB paragraph, a 1,200-line code block,
        /// a 240-row table, a 150-item list and a 60 KB paragraph, about 8 KB a second (the chat
        /// scroll bench's `giantstream` pass: what showing more of an answer costs as its last
        /// block grows).
        case giant
        /// One answer of about 4,000 words (`4k`): eight sections of one shape and a long paragraph
        /// between them, three words at a time at about 75 words a second (the chat scroll bench's
        /// `stream4k` passes: what a streamed delta costs as the answer grows).
        case fourK
        /// The same answer 2,000 characters at a time, one delta every 0.4 s (`4kburst`).
        case fourKBurst
        /// One answer with one thing arriving in the middle of it, or one worst-case answer
        /// (`StressCodexEvents.eventTurn`: `perm`, `question`, `steer`, `subagent`, `fail`, `image`, `big200k`, ...).
        case event(String)

        public init(environment value: String?) {
            switch value {
            case "0", "off": self = .off
            case "1", "on": self = .continuous
            case "long": self = .long
            case "giant": self = .giant
            case "4k": self = .fourK
            case "4kburst": self = .fourKBurst
            default: self = .normal
            }
        }
    }

    /// Posted (DEBUG) to start or stop the streaming of opened chats while the app runs:
    /// `userInfo["on"]` true is ``Stream/continuous``, false ``Stream/off`` (the chat scroll bench).
    public static let streamNotification = Notification.Name("cmux.stress.stream")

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
    /// `CMUX_MOBILE_STRESS_RICH`: `1` or `hosted` (see `StressRichMarkdown`); unset: the recorded turns alone.
    private static let richMode: String? = ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_RICH"].flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
    private static let pageDelay = Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_PAGE_DELAY_MS"] ?? "") ?? 0
    /// `CMUX_MOBILE_STRESS_STEER=N`: every Nth turn of a chat's history has a message steered into
    /// it (a second `user_message` under another prompt id, the row a phone's first-show check
    /// measured 4 to 40 times too tall, 2026-12-07 to 12-10). 0: none, as the recorded turns have none.
    private static let steerEvery = max(0, Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_STEER"] ?? "") ?? 0)
    /// `CMUX_MOBILE_STRESS_STEER_TWICE=1`: a turn with a steered message has a second one, after
    /// its fourth record (a phone's chats: one cell in six is a SwiftUI row).
    private static let steersTwice = ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_STEER_TWICE"] == "1"
    private static let steerTexts = [
        "Also keep the terminal's scroll position.",
        "Before you change the dialer, check whether the retry timer already backs off, and say which file owns it.",
        "One more thing: the reconnect banner should not flash when the link comes back in under a second. Keep the old copy.",
        "Start the backoff at 250 ms.",
    ]
    /// Earlier turns a chat has when it first opens (`CMUX_MOBILE_STRESS_HISTORY`; nil: two).
    private let history: Int?
    /// `CMUX_MOBILE_STRESS_PAGE_MS=N`: a read of older records (one with a `beforeSeq`) is answered N ms
    /// late, as a Mac far away answers it. The chat's opening read is not.
    private let pageDelayMs = ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_PAGE_MS"].flatMap(Int.init) ?? 0
    private var stream: Stream
    /// A set history is a fixed-seed run: the same ids, times and pauses each launch.
    private var fixed: Bool { history != nil }
    /// Where a fixed-seed run's history starts (2026-11-30T00:00:00Z, in ms).
    static let fixedEpoch: Double = 1_796_000_000_000
    private let report: @Sendable (String, Activity) async -> Void
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    private var outbox: AsyncStream<Data>.Continuation?
    private var rng = StressRandom(seed: 7)
    private var turnCount = 0
    /// Event turns built so far (`Stream.event`): each names its own subagent and image.
    private var eventSerial = 0
    /// Bumped by each seed: a turn of the last seed's chats stops writing.
    private var generation = 0
    /// Chats that run turns by themselves: the last few opened.
    private var running: [String] = []
    static let autoChats = 4

    init(turns: [Turn], recordedCwd: String, speed: Double = 1, history: Int? = nil, stream: Stream = .normal,
         report: @escaping @Sendable (String, Activity) async -> Void = { _, _ in }) {
        self.turns = turns
        self.recordedCwd = recordedCwd
        self.speed = max(speed, 0.05)
        self.history = history.map { min(max($0, 0), 5000) }
        self.stream = stream
        self.report = report
    }

    /// The Mac with the recorded turns (``StressCodexTurns``).
    public static func recorded(speed: Double = 1, history: Int? = nil, stream: Stream = .normal,
                                report: @escaping @Sendable (String, Activity) async -> Void = { _, _ in }) -> StressCodexMac {
        let doc = StressCodexTurns.document
        return StressCodexMac(turns: Self.turns(doc), recordedCwd: doc["cwd"]?.stringValue ?? "", speed: speed,
                              history: history, stream: stream, report: report)
    }

    /// Starts or stops the opened chats' own turns (``streamNotification``). A running turn ends by itself.
    public func setStream(_ stream: Stream) {
        guard stream != self.stream else { return }
        self.stream = stream
        for id in running {
            sessions[id]?.auto?.cancel()
            sessions[id]?.auto = nil
            startAuto(id)
        }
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
                "hasMore": .bool(page.hasMore),
                "lastSeq": .number(Double(session.seq)),
                "events": .array(page.events),
            ]))
            await opened(sessionID)
        case "_acpmux/events":
            // `CMUX_MOBILE_STRESS_PAGE_DELAY_MS=N`: an older page takes that long to come, as it does
            // from a Mac on a slow link (the transcript's top spinner, `ChatEdgeSpinners`).
            if Self.pageDelay > 0 { try? await Task.sleep(for: .milliseconds(Self.pageDelay)) }
            let page = self.page(sessionID, params)
            let result = JSONValue.object(["events": .array(page.events), "hasMore": .bool(page.hasMore)])
            if pageDelayMs > 0, params["beforeSeq"]?.numberValue != nil {
                let wait = pageDelayMs
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(wait))
                    await self?.reply(id, result)
                }
            } else {
                reply(id, result)
            }
        case "session/prompt":
            guard sessions[sessionID] != nil else { return fail(id, "no session \(sessionID)") }
            let text = (params["prompt"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            let promptID = params["_meta"]?["acpmux"]?["promptId"]?.stringValue ?? UUID().uuidString.lowercased()
            // A message steered into the running turn: a second `user_message` of that turn, where it went in.
            if params["_meta"]?["acpmux"]?["steer"] == .bool(true), sessions[sessionID]?.turn != nil,
               let running = sessions[sessionID]?.runningTurnID {
                append(sessionID, "mux", "user_message", .object([
                    "turnId": .string(running), "promptId": .string(promptID), "steer": .bool(true), "text": .string(text),
                ]))
                reply(id, .object(["stopReason": .string("end_turn")]))
                return
            }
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
            sessions[sessionID]?.lastAnswers = params["answers"]
            ask.answer.resume(returning: params["optionId"]?.stringValue)
            reply(id, .object([:]))
        case "_acpmux/attachment":
            // An event turn's prompt image, late (`StressCodexEvents.imageDelayMs`): the row is on screen first.
            guard let data = Self.eventImage(params["id"]?.stringValue ?? "") else { return reply(id, .object([:])) }
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Self.imageDelayMs))
                await self?.reply(id, .object(["data": .string(data)]))
            }
        default:
            reply(id, .object([:]))
        }
    }

    /// The page's JSON size when the caller names no `maxBytes`, and the most it may name
    /// (acpmux `hub/paging.rs` `DEFAULT_PAGE_BYTES`, `MAX_PAGE_BYTES`).
    static let defaultPageBytes = 1 << 20
    static let maxPageBytes = 4 << 20

    /// The page a read asks for, as acpmux answers it (`Hub::events_page`, `server/requests.rs`):
    /// the records of `kinds` with `afterSeq < seq < beforeSeq`, at most `limit` of them and about
    /// `maxBytes` of JSON (always one record at least). With no `afterSeq`, or with a `beforeSeq`,
    /// they are the newest ones in the range, and `hasMore` says older ones are left; else the
    /// oldest, and `hasMore` says newer ones are.
    private func page(_ sessionID: String, _ params: JSONValue) -> (events: [JSONValue], hasMore: Bool) {
        guard let session = sessions[sessionID] else { return ([], false) }
        let after = Int(params["afterSeq"]?.numberValue ?? 0)
        let before = params["beforeSeq"]?.numberValue.map { $0 >= Double(Int.max) ? Int.max : Int($0) } ?? .max
        let newest = params["afterSeq"]?.numberValue == nil || params["beforeSeq"]?.numberValue != nil
        let asked = params["limit"]?.numberValue.map { Int($0) } ?? 0
        let limit = asked > 0 ? asked : Int.max
        let maxBytes = min(params["maxBytes"]?.numberValue.map { Int($0) } ?? Self.defaultPageBytes, Self.maxPageBytes)
        let kinds = params["kinds"]?.arrayValue.map { Set($0.compactMap(\.stringValue)) }
        // A group (acpmux `hub/paging.rs` `EventFilter`) holds every record this Mac writes:
        // all of them are a chat transcript's.
        let all = kinds.map { $0.isEmpty || !$0.isDisjoint(with: ["transcript", "all", "mux", "wire"]) } ?? true
        // A record's seq is its place in the journal, from 1.
        let low = max(after, 0), high = min(before - 1, session.records.count)
        guard low < high else { return ([], false) }
        var picked: [Int] = []
        var bytes = 0
        var more = false
        let order = newest ? Array(stride(from: high - 1, through: low, by: -1)) : Array(low..<high)
        for index in order {
            if !all, let kinds, !kinds.contains(session.records[index]["kind"]?.stringValue ?? "") { continue }
            let size = index < session.sizes.count ? session.sizes[index] : 0
            if picked.count == limit || (!picked.isEmpty && bytes + size > maxBytes) {
                more = true
                break
            }
            bytes += size
            picked.append(index)
        }
        if newest { picked.reverse() }
        return (picked.map { session.records[$0] }, more)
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
        // A run that sets the stream (the scroll bench) opens on no approval: nothing answers it.
        if stream == .normal, session.asksFirst, session.turn == nil, let turn = ask {
            sessions[sessionID]?.asksFirst = false
            start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
        }
        startAuto(sessionID)
    }

    /// The chat's own turns, as ``stream`` says: none, one every 4 to 12 s, or one after another.
    private func startAuto(_ sessionID: String) {
        guard sessions[sessionID] != nil, sessions[sessionID]?.auto == nil, stream != .off else { return }
        let speed = self.speed
        let continuous = stream != .normal
        // `CMUX_MOBILE_STRESS_STREAM_FIRST_MS=N`: the first of them begins that long after the chat opens (600 by default).
        var first = ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_STREAM_FIRST_MS"].flatMap(Double.init).map { $0 / 1000 }
        sessions[sessionID]?.auto = Task { [weak self] in
            while !Task.isCancelled {
                let wait = continuous ? first ?? 0.6 : Double.random(in: 4...12) / speed
                first = nil
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                await self?.autoTurn(sessionID)
            }
        }
    }

    private func autoTurn(_ sessionID: String) {
        guard let session = sessions[sessionID], session.turn == nil, session.queue.isEmpty, session.ask == nil,
              !turns.isEmpty else { return }
        // One after another: only turns that end by themselves (an approval would wait for a person).
        if stream == .long || stream == .giant {
            let turn = stream == .giant ? Self.giantAnswer() : Self.longAnswer()
            start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
            return
        }
        if stream == .fourK || stream == .fourKBurst {
            let turn = Self.fourKAnswer(burst: stream == .fourKBurst)
            start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
            return
        }
        if case .event(let kind) = stream {
            eventSerial += 1
            let asking = turns.first { $0.asks && $0.afterAllow?.result["status"]?.stringValue == "completed" } ?? turns.first(where: \.asks)
            let turn = Self.eventTurn(kind, serial: eventSerial, asking: asking)
            start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
            return
        }
        let pool = stream == .continuous ? turns.filter { !$0.asks } : turns
        guard !pool.isEmpty else { return }
        let turn = pool[rng.below(pool.count)]
        start(turn, text: turn.prompt, promptID: nil, reply: nil, in: sessionID)
    }

    private func startNext(_ sessionID: String) {
        guard sessions[sessionID]?.turn == nil, let next = sessions[sessionID]?.queue.first, !turns.isEmpty else { return }
        sessions[sessionID]?.queue.removeFirst()
        // The scroll bench's own message names its turn (`bench:7 ...`: the recorded turn 7; `bench:4k ...`:
        // the 4,000-word answer), so each run answers with the same one.
        if next.text.hasPrefix("bench:") {
            let name = next.text.dropFirst(6).prefix { !$0.isWhitespace }
            let turn = name == "4k" ? Self.fourKAnswer(burst: false) : turns[(Int(name) ?? 0) % turns.count]
            return start(turn, text: next.text, promptID: next.promptID, reply: next.reply, in: sessionID)
        }
        // A person's message gets any turn; failures are rarer than in the mock's own mix.
        var turn = turns[rng.below(turns.count)]
        if turn.result["status"]?.stringValue == "failed", rng.chance(60) { turn = turns[rng.below(turns.count)] }
        start(turn, text: next.text, promptID: next.promptID, reply: next.reply, in: sessionID)
    }

    private func start(_ turn: Turn, text: String, promptID: String?, reply: JSONValue?, in sessionID: String) {
        turnCount += 1
        let turnID: String, tag: String
        if fixed, let live = sessions[sessionID]?.liveTurns {
            // A fixed-seed run: the chat's nth live turn has the same ids each launch.
            sessions[sessionID]?.liveTurns = live + 1
            turnID = Self.fixedTurnID(chat: order.firstIndex(of: sessionID) ?? 0, group: 0x9000, index: live)
            tag = "l\(live)"
        } else {
            turnID = UUID().uuidString.lowercased()
            tag = "t\(turnCount)"
        }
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
        sessions[sessionID]?.runningTurnID = turnID
        var prompt: [String: JSONValue] = ["turnId": .string(turnID), "text": .string(text), "promptId": .string(promptID)]
        if !turn.promptImages.isEmpty { prompt["images"] = .array(turn.promptImages) }
        append(sessionID, "mux", "user_message", .object(prompt))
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
                    var outcome: [String: JSONValue] = ["outcome": .string("selected"), "optionId": .string(option)]
                    // A question's answers, as acpmux puts them into the tool's input.
                    if let answers = sessions[sessionID]?.lastAnswers {
                        outcome["_meta"] = .object(["updatedInput": .object(["answers": answers])])
                    }
                    after = .object(["dir": .string("mux"), "kind": .string("permission_decision"), "msg": .object([
                        "permissionId": .string(permissionID), "outcome": .object(outcome),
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
        sessions[sessionID]?.runningTurnID = nil
        sessions[sessionID]?.lastAnswers = nil
        await setStatus(sessionID, "idle", kind: "turn_result")
        if let replyID, replyID != .null {
            reply(replyID, .object(["stopReason": .string(cancelled ? "cancelled" : "end_turn")]))
        }
        startNext(sessionID)
    }

    /// One message of five giant blocks, streamed 40 bytes or so at a time, 200 times a second.
    static func giantAnswer() -> Turn {
        let words = ["the", "retry", "budget", "is", "**per host**,", "with", "*full jitter*", "between", "attempts;", "`frame.rs`",
                     "costs", "$5", "and", "$6", "a", "turn,", "a_1", "+", "a_2", "holds,", "snake_case", "stays,", "[the policy](https://example.com/retry)",
                     "says", "~~never~~", "once."]
        func prose(_ bytes: Int) -> String {
            var out = ""
            var index = 0
            while out.utf8.count < bytes {
                out += words[index % words.count] + (index % 23 == 22 ? "\n" : " ")
                index += 1
            }
            return out
        }
        var text = "## One answer, five giant blocks\n\n" + prose(20_000) + "\n\n```swift\n"
        for line in 1...1200 {
            text += "    let value\(line) = store.rows[\(line)].height + measure(rows[\(line)], width: width) // line \(line)\n"
        }
        text += "```\n\n| File | Before | After | Note |\n| --- | ---: | ---: | --- |\n"
        for row in 1...240 {
            text += "| `src/store/row\(row).rs` | \(row * 3) ms | \(row) ms | **kept** in place, *row \(row)* |\n"
        }
        text += "\n"
        for item in 1...150 {
            text += "\(item). The list keeps `row \(item)` where it is, with **one** stable identity and *no* shift.\n"
            if item % 5 == 0 { text += "   - A nested point under \(item): an update never moves a row the person reads.\n" }
        }
        text += "\n" + prose(60_000) + "\n"
        var records: [JSONValue] = []
        var chunk = ""
        func emit() {
            guard !chunk.isEmpty else { return }
            let update: JSONValue = .object([
                "content": .object(["text": .string(chunk), "type": .string("text")]),
                "messageId": .string("giant_1"), "sessionUpdate": .string("agent_message_chunk"),
            ])
            records.append(.object([
                "dir": .string("in"), "kind": .string("agent_message_chunk"), "pauseMs": .number(5),
                "msg": .object(["jsonrpc": .string("2.0"), "method": .string("session/update"),
                                "params": .object(["sessionId": .string(""), "update": update])]),
            ]))
            chunk = ""
        }
        for character in text {
            chunk.append(character)
            if chunk.utf8.count >= 40, character == " " || character == "\n" { emit() }
        }
        emit()
        return Turn(prompt: "bench: one giant answer", records: records, result: .object(["status": .string("completed")]),
                    afterAllow: nil, afterDecline: nil)
    }

    /// One message of about 4,000 words: sections 1 to 4, one 640-word paragraph, sections 5 to 8.
    /// Every section has the same shape (two paragraphs, a list, a code block, a table, a longer
    /// paragraph), so the first tenth of the answer and the last are the same work on a shorter and
    /// a longer answer. Three words at a time, 25 times a second (about 75 words a second);
    /// `burst`: 2,000 characters at a time, one delta every 0.4 s.
    ///
    /// The prompt ends with `|` and the answer's size in UTF-8 bytes at the end of each of its ten
    /// parts (the four sections, the paragraph's two halves, the four sections): the chat scroll
    /// bench cuts its phases where the store has received each.
    static func fourKAnswer(burst: Bool) -> Turn {
        let words = ["the", "retry", "budget", "is", "**per host**,", "with", "*full jitter*", "between", "attempts;", "`frame.rs`",
                     "costs", "five", "and", "six", "a", "turn,", "holds,", "snake_case", "stays,", "[the policy](https://example.com/retry)",
                     "says", "~~never~~", "once", "when", "rows", "keep", "their", "place", "under"]
        func prose(_ count: Int, from start: Int) -> String {
            (0..<count).map { words[(start + $0 * 7) % words.count] }.joined(separator: " ")
        }
        func section(_ number: Int) -> String {
            var text = "## Section \(number): what one streamed delta costs\n\n"
            text += prose(60, from: number) + ".\n\n" + prose(50, from: number + 3) + ".\n\n"
            for item in 1...6 { text += "- `row \(number).\(item)`: " + prose(8, from: item) + ".\n" }
            text += "\n```swift\n"
            for line in 1...10 {
                text += "    let height\(line) = measure(rows[\(number * 100 + line)], width: width) // section \(number)\n"
            }
            text += "```\n\n| File | Before | After |\n| --- | ---: | ---: |\n"
            for row in 1...6 { text += "| `src/store/row\(number)_\(row).rs` | \(row * 7) ms | \(row) ms |\n" }
            return text + "\n" + prose(90, from: number + 5) + ".\n\n"
        }
        var text = ""
        var marks: [Int] = []
        for number in 1...4 {
            text += section(number)
            marks.append(text.utf8.count)
        }
        text += prose(320, from: 11) + " "
        marks.append(text.utf8.count)
        text += prose(320, from: 13) + ".\n\n"
        marks.append(text.utf8.count)
        for number in 5...8 {
            text += section(number)
            marks.append(text.utf8.count)
        }
        var records: [JSONValue] = []
        var chunk = ""
        var spaces = 0
        func emit() {
            guard !chunk.isEmpty else { return }
            let update: JSONValue = .object([
                "content": .object(["text": .string(chunk), "type": .string("text")]),
                "messageId": .string("fourk_1"), "sessionUpdate": .string("agent_message_chunk"),
            ])
            records.append(.object([
                "dir": .string("in"), "kind": .string("agent_message_chunk"), "pauseMs": .number(burst ? 400 : 40),
                "msg": .object(["jsonrpc": .string("2.0"), "method": .string("session/update"),
                                "params": .object(["sessionId": .string(""), "update": update])]),
            ]))
            chunk = ""
            spaces = 0
        }
        for character in text {
            chunk.append(character)
            guard character == " " || character == "\n" else { continue }
            spaces += 1
            if burst ? chunk.utf8.count >= 2000 : spaces >= 3 { emit() }
        }
        emit()
        let prompt = "bench: one 4,000-word answer |" + marks.map(String.init).joined(separator: ",")
        return Turn(prompt: prompt, records: records, result: .object(["status": .string("completed")]),
                    afterAllow: nil, afterDecline: nil)
    }

    /// One message of `parts` sections streamed a word at a time: 40 a second for 8 s, then 150.
    static func longAnswer(parts: Int = 14) -> Turn {
        var text = ""
        for part in 1...parts {
            text += """
            ## Part \(part): Frame decode tracing

            See [the retry policy](https://example.com/docs/retry) for the numbers behind this choice. Inline math-like text (a_1 + a_2 = b^2) and paths like `~/Library/Application Support/cmux` appear mid-sentence. Unicode holds too: café, naïve, 日本語のテキスト. When the person scrolls up, the view stops following the tail until they return to the bottom.

            > Each delta is appended to the tail block only; nothing above the fold is measured again.

            The retry budget is **per host**, with *full jitter* between attempts and a cap of 30 000 ms. A turn that streams for a minute should cost the same per frame at its end as at its start.

            ```swift
            func apply(_ delta: TranscriptDelta) {
                guard let last = rows.indices.last else { return }
                rows[last].text.append(delta.text)
                heights[last] = measure(rows[last])
                if followsTail { scrollToBottom(animated: false) }
            }
            ```

            - `src/net/retry.rs`: When the person scrolls up, the view stops following the tail.
            - `scripts/release.sh`: The list keeps one stable identity per row.
              - A nested point: an update never moves a row the person is reading.
            - `crates/link/src/frame.rs`: A turn that streams for a minute costs the same.

            | File | Before | After |
            | --- | --- | --- |
            | `src/store/workspace.rs` | 8 ms | 2 ms |
            | `crates/link/src/frame.rs` | 39 ms | 3 ms |
            | `src/net/retry.rs` | 31 ms | 2 ms |

            1. Long words such as `UICollectionViewCompositionalLayoutSectionProvider` must wrap without clipping.
            2. The list keeps one stable identity per row, so an update never moves a row the person is reading.


            """
        }
        var records: [JSONValue] = []
        var word = ""
        var count = 0
        func emit() {
            guard !word.isEmpty else { return }
            let update: JSONValue = .object([
                "content": .object(["text": .string(word), "type": .string("text")]),
                "messageId": .string("long_1"), "sessionUpdate": .string("agent_message_chunk"),
            ])
            records.append(.object([
                "dir": .string("in"), "kind": .string("agent_message_chunk"),
                "pauseMs": .number(count < 320 ? 25 : 6.6),
                "msg": .object(["jsonrpc": .string("2.0"), "method": .string("session/update"),
                                "params": .object(["sessionId": .string(""), "update": update])]),
            ]))
            count += 1
            word = ""
        }
        for character in text {
            word.append(character)
            if character == " " || character == "\n" { emit() }
        }
        emit()
        return Turn(prompt: "bench: one long answer", records: records, result: .object(["status": .string("completed")]),
                    afterAllow: nil, afterDecline: nil)
    }

    /// How long acpmux took to relay `record`, about: streamed text quickly, a tool's run longer.
    private func pause(_ record: JSONValue) -> Duration {
        if let ms = record["pauseMs"]?.numberValue { return .microseconds(Int(ms * 1000)) }
        let ms: ClosedRange<Double> = switch record["kind"]?.stringValue {
        case "agent_message_chunk", "agent_thought_chunk": 25...80
        case "tool_call": 250...600
        case "tool_call_update": 300...1100
        case "plan": 150...350
        case "permission_request", "permission_decision": 0...0
        default: 60...150
        }
        let unit = fixed ? Double(rng.below(10_000)) / 10_000 : Double.random(in: 0...1)
        return .milliseconds(Int((ms.lowerBound + (ms.upperBound - ms.lowerBound) * unit) / speed))
    }

    /// A turn id that is the same each launch (uuid-shaped, as acpmux's are).
    static func fixedTurnID(chat: Int, group: Int, index: Int) -> String {
        String(format: "0199c0de-b0b0-7000-%04x-%04x%08x", group & 0xffff, chat & 0xffff, index)
    }

    /// `record` as this chat's: its folder, its session, and ids of its own turn (a tool call's,
    /// an approval's), as two turns of one chat never share them.
    private func localize(_ value: JSONValue, tag: String, cwd: String, sessionID: String, key: String? = nil) -> JSONValue {
        switch value {
        case .string(let text):
            switch key {
            // A message id too: the same recorded turn is replayed many times, and two turns of a chat
            // never share a message (rows are named by it).
            case "toolCallId", "permissionId", "messageId": return .string("\(tag)-\(text)")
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

    /// A first open: the chat has two earlier turns (finished, never asking), or
    /// `CMUX_MOBILE_STRESS_HISTORY` of them: every finished recorded turn in a fixed shuffle
    /// (text answers, tool runs, long outputs), with the same ids and times each launch.
    private func writeHistory(_ sessionID: String) {
        guard let session = sessions[sessionID] else { return }
        let finished = turns.filter { !$0.asks && $0.result["status"]?.stringValue == "completed" }
        guard !finished.isEmpty else { return }
        let chat = order.firstIndex(of: sessionID) ?? 0
        let count = history ?? 2
        var pick = StressRandom(seed: 0xC0DE &+ UInt64(chat))
        var at = fixed ? Self.fixedEpoch : Date().addingTimeInterval(-3600).timeIntervalSince1970 * 1000
        for index in 0..<count {
            turnCount += 1
            let turn = fixed ? finished[pick.below(finished.count)] : finished[rng.below(finished.count)]
            let turnID = fixed ? Self.fixedTurnID(chat: chat, group: 0x8000, index: index) : UUID().uuidString.lowercased()
            let tag = fixed ? "h\(index)" : "t\(turnCount)"
            let text = index == 0 && !session.title.isEmpty ? session.title : turn.prompt
            append(sessionID, "mux", "user_message", .object(["turnId": .string(turnID), "text": .string(text), "promptId": .string(turnID)]), at: at, notify: false)
            append(sessionID, "mux", "turn_started", .object(["turnId": .string(turnID)]), at: at, notify: false)
            // `CMUX_MOBILE_STRESS_STEER=N`: every Nth turn has a message steered into it after its second record.
            let steers = Self.steerEvery > 0 && index % Self.steerEvery == Self.steerEvery - 1
            for (place, record) in turn.records.enumerated() {
                at += 400
                append(sessionID, localize(record, tag: tag, cwd: session.cwd, sessionID: sessionID), at: at, notify: false)
                if steers, place == min(1, turn.records.count - 1) {
                    at += 200
                    append(sessionID, "mux", "user_message", .object([
                        "turnId": .string(turnID), "promptId": .string(turnID + "-s"), "steer": .bool(true),
                        "text": .string(Self.steerTexts[(index / Self.steerEvery) % Self.steerTexts.count]),
                    ]), at: at, notify: false)
                }
                if steers, Self.steersTwice, turn.records.count > 4, place == 3 {
                    at += 200
                    append(sessionID, "mux", "user_message", .object([
                        "turnId": .string(turnID), "promptId": .string(turnID + "-s2"), "steer": .bool(true),
                        "text": .string(Self.steerTexts[(index / Self.steerEvery + 1) % Self.steerTexts.count]),
                    ]), at: at, notify: false)
                }
            }
            // `CMUX_MOBILE_STRESS_RICH` (`1`, or `hosted` for display math too): one more answer with the
            // markdown a real chat holds (`StressRichMarkdown`), so the list has the rows a real chat has.
            if let rich = Self.richMode {
                at += 400
                let message = StressRichMarkdown.message(index: chat &* 100_003 &+ index, hosted: rich == "hosted")
                let update: JSONValue = .object([
                    "content": .object(["text": .string(message), "type": .string("text")]),
                    "messageId": .string("\(tag)-rich-\(sessionID)"), "sessionUpdate": .string("agent_message_chunk"),
                ])
                let msg: JSONValue = .object([
                    "jsonrpc": .string("2.0"), "method": .string("session/update"),
                    "params": .object(["sessionId": .string(sessionID), "update": update]),
                ])
                append(sessionID, "in", "agent_message_chunk", msg, at: at, notify: false)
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
        if fields["kind"]?.stringValue == "turn_started" { session.turnsBegun += 1 }
        // As acpmux sizes a record in a page (`record_bytes`: its JSON and the reply's share).
        session.sizes.append(((try? JSONEncoder().encode(stamped))?.count ?? 0) + 120)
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
            // The history is written at the first attach (`writeHistory`): until then, the turns it will have.
            "turnCount": .number(Double(session.records.isEmpty ? (history ?? 2) : session.turnsBegun)),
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

    /// The seeded chats open on the stress Mac now (a launch that opens one by itself waits for this).
    public static var isReady: Bool { hub != nil }
    /// The stress Mac's chats are listed in the hub (its first `_acpmux/watch` was answered), as they
    /// are by the time a person opens one from the Workspaces list.
    public static var isListed: Bool { hub?.isReady == true }

    /// Once at launch, before any seed (DEBUG and Demo builds). The stress Mac, and the decoding of its
    /// recorded turns (``StressCodexTurns``), wait for the first seed: decoded here, on the main thread,
    /// they held every launch's first frames of Home 25 to 35 ms, a sign-in's included, with no
    /// stress fleet asked for (T48's main-thread stacks).
    public static func install(fleet: StressMockFleet = .shared, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard makeMac == nil else { return }
        let speed = environment["CMUX_MOBILE_STRESS_MOCK_SPEED"].flatMap(Double.init) ?? 1
        // `CMUX_MOBILE_STRESS_HISTORY=N`: a chat opens on N earlier turns, read a page at a time.
        // `CMUX_MOBILE_STRESS_STREAM=0|1`: opened chats run no turn, or one after another.
        let history = environment["CMUX_MOBILE_STRESS_HISTORY"].flatMap(Int.init)
        let stream = StressCodexMac.Stream(environment: environment["CMUX_MOBILE_STRESS_STREAM"])
        _ = NotificationCenter.default.addObserver(forName: StressCodexMac.streamNotification, object: nil, queue: .main) { note in
            let on = note.userInfo?["on"] as? Bool ?? false
            let long = note.userInfo?["long"] as? Bool ?? false
            let giant = note.userInfo?["giant"] as? Bool ?? false
            let fourK = note.userInfo?["fourk"] as? Bool ?? false
            let burst = note.userInfo?["burst"] as? Bool ?? false
            let event = note.userInfo?["event"] as? String
            let kind: StressCodexMac.Stream = event.map { .event($0) } ?? (fourK ? (burst ? .fourKBurst : .fourK) : giant ? .giant : long ? .long : .continuous)
            Task { @MainActor in await StressCodexLink.mac?.setStream(on ? kind : .off) }
        }
        makeMac = {
            StressCodexMac.recorded(speed: speed, history: history, stream: stream) { tabID, activity in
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
