#if os(iOS)
import CmuxAgentQuestion
import Foundation
import Observation

/// The acpmux daemon the Mac's chat page talks to, played over the chat store (engine E).
///
/// On the Mac the page speaks acpmux's JSON-RPC to the daemon through the app's transport (`transport.send`,
/// pushes to `cmuxAcpmuxTransport.receive`). Here the same frames reach this bridge, which answers from a session
/// log derived from ``AgentChatStore``'s turns: the store stays the chat's one source (mock, ListStress and live
/// chats alike), and what the page asks of the daemon (answer an ask, Stop, send) goes back to the store.
///
/// The log takes each turn's parts when the turn comes in, numbered as the daemon numbers records (seq), and draws
/// a part's record only when the page reads it: a 10k-message chat costs a page of records at open, not its whole
/// history. Later changes (a streamed token, a tool's result, an answered ask) become records of their own, as the
/// daemon logs them. Older turns the store reads (``AgentChatStore/loadEarlier()``) take seqs below the oldest.
@MainActor
final class EngineEBridge {
    let store: AgentChatStore
    /// The session id the page knows the chat by.
    let session: String
    /// Sends JSON-RPC frames (replies and notifications) to the page, in order.
    var send: (([String]) -> Void)?

    private struct Entry {
        let seq: Int
        let at: Int
        let kind: String
        let body: Body
    }

    private enum Body {
        /// A part of a turn as the log took it (`base`).
        case part(String, EngineEPart)
        /// A record made from a change after that.
        case stored(EngineEJSON)
    }

    /// The first seq, so an older page can count down from it without ever reaching 0.
    static let firstSeq = 1_000_000_000
    private var entries: [Entry] = []
    /// Each turn as its log parts draw it (never updated: a later change is its own record).
    private var base: [String: AgentTurn] = [:]
    /// Each turn as last compared with the store.
    private var seen: [String: AgentTurn] = [:]
    /// The ids of the turns the store had last, oldest first.
    private var order: [String] = []
    private var lowestSeq = EngineEBridge.firstSeq
    private var nextSeq = EngineEBridge.firstSeq
    /// The page attached: changes go to it as `_acpmux/event` notifications.
    private var attached = false
    /// Older pages the page asked for while the store reads them from the Mac.
    private var waitingOlder: [(token: Int, id: Any, before: Int, params: EngineEJSON)] = []
    private var waitToken = 0
    private var olderDeadline: Task<Void, Never>?
    private var observing = false
    private var syncQueued = false

    init(store: AgentChatStore) {
        self.store = store
        session = store.summary.acpmuxSessionID ?? store.summary.id
        for turn in store.turns { take(turn, at: nil) }
        order = store.turns.map(\.id)
        observe()
    }

    // MARK: The log

    /// Logs `turn`'s parts: at the end (`at` nil) or counting down from the oldest record (an older page).
    @discardableResult
    private func take(_ turn: AgentTurn, at older: Int?) -> [Entry] {
        base[turn.id] = turn
        seen[turn.id] = turn
        let parts = EngineERecords.parts(of: turn)
        var made: [Entry] = []
        made.reserveCapacity(parts.count)
        var seq = older ?? nextSeq
        for part in parts {
            made.append(Entry(seq: seq, at: EngineERecords.milliseconds(part.at), kind: part.kind, body: .part(turn.id, part.part)))
            seq += 1
        }
        if older == nil {
            entries.append(contentsOf: made)
            nextSeq = seq
        }
        return made
    }

    private func keep(_ record: EngineEJSON) -> Entry {
        let entry = Entry(seq: nextSeq, at: EngineERecords.milliseconds(Date()), kind: record["kind"] as? String ?? "", body: .stored(record))
        nextSeq += 1
        entries.append(entry)
        return entry
    }

    /// The record `entry` stands for, as the daemon sends it, or nil when it draws nothing now.
    private func render(_ entry: Entry) -> EngineEJSON? {
        var record: EngineEJSON
        switch entry.body {
        case .stored(let stored):
            record = stored
        case .part(let turnID, let part):
            guard let turn = base[turnID], let made = EngineERecords.record(part, of: turn, session: session) else { return nil }
            record = made
        }
        record["sessionId"] = session
        record["seq"] = entry.seq
        record["at"] = entry.at
        return record
    }

    // MARK: Following the store

    private func observe() {
        withObservationTracking {
            _ = store.turns
            _ = store.isLoadingEarlier
            _ = store.hasEarlierHistory
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.queueSync() }
        }
    }

    private func queueSync() {
        observe()
        guard !syncQueued else { return }
        syncQueued = true
        // The store applies a frame's tokens in one change; reading it once that change is done sends them as one push.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.syncQueued = false
            self.sync()
        }
    }

    /// Compares the store's turns with the log: older turns go in at the front, new ones and changes at the end.
    func sync() {
        let turns = store.turns
        var pushed: [Entry] = []
        var older: [AgentTurn] = []
        let firstKnown = turns.firstIndex { seen[$0.id] != nil }
        for (index, turn) in turns.enumerated() {
            if let was = seen[turn.id] {
                guard was != turn else { continue }
                for record in changes(from: was, to: turn) { pushed.append(keep(record)) }
                seen[turn.id] = turn
            } else if let firstKnown, index < firstKnown {
                older.append(turn)
            } else {
                pushed.append(contentsOf: take(turn, at: nil))
            }
        }
        if !older.isEmpty { prepend(older) }
        order = turns.map(\.id)
        if attached, !pushed.isEmpty {
            send?(pushed.compactMap(render).map { notification("_acpmux/event", $0) })
        }
        answerWaitingOlder(force: false)
    }

    private func prepend(_ turns: [AgentTurn]) {
        let count = turns.reduce(0) { $0 + EngineERecords.parts(of: $1).count }
        var seq = lowestSeq - count
        lowestSeq = seq
        var made: [Entry] = []
        for turn in turns {
            let taken = take(turn, at: seq)
            made.append(contentsOf: taken)
            seq += taken.count
        }
        entries.insert(contentsOf: made, at: 0)
    }

    /// The records a turn's change adds: streamed text as the chunk it grew by, a changed tool call whole, an
    /// answer to an ask, new items, and the turn's end.
    private func changes(from old: AgentTurn, to new: AgentTurn) -> [EngineEJSON] {
        var out: [EngineEJSON] = []
        var oldIndex: [String: Int]?
        for (index, item) in new.items.enumerated() {
            let was: TurnItem?
            if index < old.items.count, old.items[index].id == item.id {
                was = old.items[index]
            } else {
                if oldIndex == nil {
                    oldIndex = Dictionary(old.items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
                }
                was = oldIndex?[item.id].map { old.items[$0] }
            }
            guard let was else {
                if let record = EngineERecords.itemRecord(item, session: session) { out.append(record) }
                if let decision = EngineERecords.decision(of: item) { out.append(EngineERecords.mux("permission_decision", decision)) }
                continue
            }
            guard was != item else { continue }
            switch (was, item) {
            case (.message(_, let before), .message(let id, let after)):
                if let grown = Self.suffix(after, over: before) { out.append(EngineERecords.messageChunk(id: id, text: grown, session: session)) }
            case (.thought(_, let before), .thought(_, let after)):
                if let grown = Self.suffix(after, over: before) { out.append(EngineERecords.thoughtChunk(grown, session: session)) }
            case (.tool, .tool(let call)):
                out.append(EngineERecords.toolUpdate(call, session: session))
            case (.permission, .permission), (.question, .question):
                if EngineERecords.decision(of: was) == nil, let decision = EngineERecords.decision(of: item) {
                    out.append(EngineERecords.mux("permission_decision", decision))
                }
            default:
                break
            }
        }
        if old.status == .running, new.status != .running, let result = EngineERecords.record(.result, of: new, session: session) {
            out.append(result)
        }
        return out
    }

    /// What `after` added to `before` when it grew at its end; nil when nothing grew or the text changed.
    static func suffix(_ after: String, over before: String) -> String? {
        let grownBytes = after.utf8.count - before.utf8.count
        guard grownBytes > 0, after.utf8.starts(with: before.utf8) else { return nil }
        return String(decoding: after.utf8.suffix(grownBytes), as: UTF8.self)
    }

    // MARK: JSON-RPC

    /// One frame from the page (`transport.send`).
    func receive(_ frame: String) {
        guard let data = frame.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? EngineEJSON,
              let method = message["method"] as? String else { return }
        let id = message["id"]
        let params = message["params"] as? EngineEJSON ?? [:]
        switch method {
        case "initialize":
            reply(id, ["protocolVersion": 1, "_meta": ["acpmux": ["origin": "local", "operations": [String](), "features": [String]()]]])
        case "_acpmux/watch":
            reply(id, params["enabled"] as? Bool == false ? [:] : ["sessions": [summary()]])
        case "_acpmux/sessions":
            reply(id, ["sessions": [summary()]])
        case "_acpmux/attach":
            attach(id, params)
        case "_acpmux/events":
            events(id, params)
        case "_acpmux/attachment":
            attachment(id, params)
        case "_acpmux/permission_respond":
            respond(params)
            reply(id, [:])
        case "session/prompt":
            prompt(params)
            reply(id, ["stopReason": "end_turn"])
        case "session/cancel":
            store.cancel()
            reply(id, [:])
        case "_acpmux/harnesses":
            reply(id, ["harnesses": [Any]()])
        default:
            // As the mock daemon: an operation this host has no part in answers empty.
            reply(id, [:])
        }
    }

    private func reply(_ id: Any?, _ result: EngineEJSON) {
        guard let id, !(id is NSNull) else { return }
        send?([Self.frame(["jsonrpc": "2.0", "id": id, "result": result])])
    }

    private func notification(_ method: String, _ params: EngineEJSON) -> String {
        Self.frame(["jsonrpc": "2.0", "method": method, "params": params])
    }

    static func frame(_ object: EngineEJSON) -> String {
        // JSONSerialization raises on a value JSON has no form for (NaN): never sent, never a crash.
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func summary() -> EngineEJSON {
        var json: EngineEJSON = [
            "sessionId": session,
            "title": store.displayTitle,
            "harness": store.summary.harness,
            "status": store.isRunning ? "running" : "idle",
            "cwd": store.summary.cwd,
            "turnCount": store.turns.count,
        ]
        if let model = store.currentModelID { json["model"] = model }
        if let branch = store.summary.branch { json["branch"] = branch }
        return json
    }

    private func attach(_ id: Any?, _ params: EngineEJSON) {
        let page: (events: [EngineEJSON], hasMore: Bool, opener: EngineEJSON?)
        if params["subagent"] is String {
            page = ([], false, nil)
        } else if let after = Self.int(params["afterSeq"]) {
            let read = self.page(after: after, before: nil, params: params, newest: false)
            page = (read.events, read.hasMore, nil)
        } else {
            let read = self.page(after: nil, before: nil, params: params, newest: true)
            page = (read.events, read.hasMore, read.hasMore ? opener(before: read.events.first) : nil)
        }
        attached = true
        reply(id, [
            "session": summary(),
            "events": page.events,
            "hasMore": page.hasMore,
            "lastSeq": nextSeq - 1,
            "turnOpener": page.opener ?? NSNull(),
        ])
    }

    private func events(_ id: Any?, _ params: EngineEJSON) {
        guard !(params["subagent"] is String) else { return reply(id, ["events": [Any](), "hasMore": false]) }
        let before = Self.int(params["beforeSeq"])
        let after = Self.int(params["afterSeq"])
        // Older than the log reaches: the store reads the page before its oldest turn from the Mac first.
        if let before, after == nil, before <= lowestSeq, store.hasEarlierHistory {
            waitToken += 1
            waitingOlder.append((waitToken, id ?? NSNull(), before, params))
            store.loadEarlier()
            olderDeadline?.cancel()
            olderDeadline = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.answerWaitingOlder(force: true)
            }
            return
        }
        let read = page(after: after, before: before, params: params, newest: before != nil || after == nil)
        reply(id, ["events": read.events, "hasMore": read.hasMore])
    }

    /// Answers the older pages asked while the store read: once it showed older turns, finished, or the wait ran out.
    private func answerWaitingOlder(force: Bool) {
        guard !waitingOlder.isEmpty else { return }
        let ready = waitingOlder.filter { force || !store.isLoadingEarlier || $0.before > lowestSeq }
        guard !ready.isEmpty else { return }
        let tokens = Set(ready.map(\.token))
        waitingOlder.removeAll { tokens.contains($0.token) }
        if waitingOlder.isEmpty { olderDeadline?.cancel() }
        for request in ready {
            let read = page(after: nil, before: request.before, params: request.params, newest: true)
            reply(request.id, ["events": read.events, "hasMore": read.hasMore])
        }
    }

    /// A page of the log as acpmux pages it (hub/paging.rs): the newest `limit` records before `before` (or after
    /// `after`, oldest first), ending before the records pass `maxBytes`, always holding one.
    private func page(after: Int?, before: Int?, params: EngineEJSON, newest: Bool) -> (events: [EngineEJSON], hasMore: Bool) {
        let limit = max(1, Self.int(params["limit"]) ?? 2000)
        let maxBytes = Self.int(params["maxBytes"]) ?? Int.max
        let kinds = (params["kinds"] as? [String]).map(Set.init) ?? []
        let wanted: (Entry) -> Bool = { entry in
            kinds.isEmpty || kinds.contains("transcript") || kinds.contains(entry.kind)
        }
        let start = after.map { lowerIndex(seqAbove: $0) } ?? 0
        let end = before.map { lowerIndex(seqAbove: $0 - 1) } ?? entries.count
        guard start < end else {
            return ([], newest && store.hasEarlierHistory && (before ?? .max) <= lowestSeq)
        }
        var out: [EngineEJSON] = []
        var bytes = 0
        var stopped = false
        let indices: [Int] = newest ? Array((start..<end).reversed()) : Array(start..<end)
        for index in indices {
            let entry = entries[index]
            guard wanted(entry), let record = render(entry) else { continue }
            if out.count >= limit { stopped = true; break }
            bytes += Self.approximateBytes(record)
            if !out.isEmpty, bytes > maxBytes { stopped = true; break }
            out.append(record)
        }
        if newest { out.reverse() }
        return (out, stopped || (newest && start == 0 && store.hasEarlierHistory))
    }

    /// The prompt of the turn a page starts inside (acpmux server/requests/turn_opener.rs): the newest
    /// non-steer `user_message` before the page's first record.
    private func opener(before first: EngineEJSON?) -> EngineEJSON? {
        guard let first, let seq = first["seq"] as? Int, first["kind"] as? String != "user_message" else { return nil }
        var index = lowerIndex(seqAbove: seq - 1) - 1
        var looked = 0
        while index >= 0, looked < 4000 {
            let entry = entries[index]
            if entry.kind == "user_message", let record = render(entry),
               ((record["msg"] as? EngineEJSON)?["steer"] as? Bool) != true {
                return record
            }
            index -= 1
            looked += 1
        }
        return nil
    }

    /// The index of the first entry whose seq is above `seq`.
    private func lowerIndex(seqAbove seq: Int) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].seq <= seq { low = mid + 1 } else { high = mid }
        }
        return low
    }

    static func approximateBytes(_ value: Any) -> Int {
        switch value {
        case let string as String: string.utf8.count + 2
        case let object as EngineEJSON: object.reduce(2) { $0 + $1.key.utf8.count + 4 + approximateBytes($1.value) }
        case let array as [Any]: array.reduce(2) { $0 + approximateBytes($1) + 1 }
        default: 8
        }
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let int as Int: int
        case let number as NSNumber: number.intValue
        case let double as Double: Int(double)
        default: nil
        }
    }

    // MARK: The page's asks of the daemon

    /// `_acpmux/permission_respond`: a permission card's choice, or a question card's answer or decline.
    private func respond(_ params: EngineEJSON) {
        guard let permissionID = params["permissionId"] as? String else { return }
        let optionID = params["optionId"] as? String
        for turn in store.turns.reversed() {
            for item in turn.items.reversed() {
                switch item {
                case .permission(let record) where record.request.id == permissionID && record.resolution == nil:
                    store.respond(to: record.request, option: record.request.options.first { $0.id == optionID })
                    return
                case .question(let question) where question.id == permissionID && question.isPending:
                    if optionID == nil || optionID == question.source.rejectOption {
                        store.decline(question)
                    } else {
                        let answer = question.recordedAnswer(EngineERecords.questionJSON(params["answers"]), optionId: optionID)
                        store.answer(question, with: answer)
                    }
                    return
                default:
                    continue
                }
            }
        }
    }

    /// `session/prompt` (the page's own composer, hidden on the phone): its words go out through the store.
    private func prompt(_ params: EngineEJSON) {
        let blocks = params["prompt"] as? [EngineEJSON] ?? []
        let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.send(prompt: text)
    }

    /// `_acpmux/attachment`: a prompt image's bytes, by the id its `user_message` named.
    private func attachment(_ id: Any?, _ params: EngineEJSON) {
        let wanted = params["id"] as? String
        for turn in store.turns.reversed() {
            if let image = turn.attachments.first(where: { $0.id == wanted }), let data = image.data {
                return reply(id, ["mimeType": EngineERecords.mimeType(data), "data": data.base64EncodedString()])
            }
        }
        reply(id, [:])
    }
}
#endif
