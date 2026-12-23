import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// acpmux session records as Metal transcript items (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`): the same records the
/// React pane reduces, read from the frames the transport hands the page (``AgentPaneMetalFeed``).
///
/// | record (`kind`, `dir`) | item |
/// | --- | --- |
/// | `user_message` (mux), `user_message_chunk` | user `.text` (`msg.text`); each of `msg.images` an `.image` (size only) |
/// | `user_message` with `_meta.provenance.kind: agent_message` or `inbox_notice` | other agents' messages: lines in its turn's fold, each opening to its words (``AgentPaneMetalReceived``) |
/// | `agent_message_chunk` | assistant `.text`, named as React names its row (``AgentPaneMetalReply``); a chunk of the same reply segment streams into the newest item |
/// | `agent_thought_chunk` | assistant `.thought`, streamed the same way |
/// | `tool_call` | `.tool` (title, status, text output); `.diff` when its content has an ACP diff; an image it returned is the row's chip (`imageSize`), opening to the picture; a shell call (`kind: execute`) says what it did (``AgentPaneMetalCommandLabel``) and opens to its Shell card |
/// | `tool_call_update` | the same item, merged (status, title, content) and replaced |
/// | `turn_result`, `turn_started` (mux) | end the streamed run: the next chunk starts a new item |
/// | `turn_result` (mux) | the turn's work folds as the React pane folds it: one `Worked for Ns` row (a `.tool` item with no
///   text; `.completed` when it hides more than thoughts, drawn with a chevron), then the turn's last reply if it ended
///   on one, then an `Edited <file>` card (the `.diff` item, counts from its line diff) for each completed edit, then
///   its footer (Copy, Fork, Timeline when it ran tools, Read aloud with a reply, More) |
/// | `turn_result` `status: failed` | the fold reads `Failed after Ns` (no chevron when it hides nothing), then the
///   error card (``AgentPaneMetalFailure``: sentence, actions, Details, ×) and the failed turn's footer (Retry, its
///   model menu, Fork), as the turn stands: the next prompt draws them again as an older turn's |
/// | `turn_result` `status: cancelled`/`interrupted` | the fold reads `Stopped after Ns` |
/// | `user_message` with `steer: true` (mux) | the person's message into the running turn: the stretch it ends gets
///   its footer over the bubble, and at the turn's end folds alone (``AgentPaneMetalSteer``) |
///
/// A fold, a tool row or an edit card the reader opens (`toggle`) opens in place: a closed fold's rows stay in the
/// list as empty stubs (``MacAgentPaneMarks``), so opening it replaces each row and the reader keeps their place.
///
/// Skipped: plans (acpmux drops them), mode and command updates, permission and question cards, next-step cards,
/// compaction notes, subagent trees, attachment chips other than images and hidden rows.
nonisolated struct AgentPaneMetalRecords {
    enum Op: Sendable {
        case append(TranscriptItem)
        case appendText([UInt8])
        case replace(Int, TranscriptItem)
        case image(id: String, base64: String)
        /// The page's rows (``AgentPaneMetalPageList``): items put in the place of others anywhere, and text put on the end
        /// of any reply.
        case splice(Range<Int>, [TranscriptItem])
        case text(Int, [UInt8])
        /// Leaves of a reply the page read, changed (``PageReply/Change``).
        case leaves(Int, PageReply.Change)
        /// The colours of the code card at `card` of an item, or of its patch (nil).
        case ink(Int, card: String?, CodeInk)
        /// The items changed in ways the other ops do not say: the feed rebuilds them from every record.
        case rebuild
    }

    var items: [TranscriptItem] = []
    /// Rows the reader opened (folds, tool rows, edit cards), by item id. The feed keeps them across rebuilds.
    var opened: Set<String>
    /// Each fold's row index and its work as drawn open (`MacAgentPaneMarks.hidden` stubs stand in while closed).
    var folds: [String: (row: Int, work: [TranscriptItem])] = [:]
    /// Rows shown only while the row over them is open (a fold's work, a message's words, a group's lines): each one's
    /// row over it, the rows under each, and each one as drawn shown (``toggle(_:)``).
    var parents: [String: String] = [:], children: [String: [String]] = [:], parts: [String: TranscriptItem] = [:]
    /// Tool call id to item index, and the call's fields merged so far.
    private var tools: [String: (index: Int, call: [String: Any])] = [:]
    /// The newest item takes text chunks of this kind and segment.
    private var streaming: (kind: TranscriptItem.Kind, segment: String?)?
    /// The running turn: its first item and its start (ms); another agent's message that starts the next turn.
    private(set) var turn: (start: Int, at: Double)?
    private var received: Int?
    /// The person's messages into the running turn (steers): each one's bubble id and time (ms).
    var steers: [(id: String, at: Double)] = []
    /// Folds that draw open until the reader closes them (`closed:<fold>` in `opened`): a turn that only took a message.
    var opensOpen: Set<String> = []
    /// The newest prompt's seq (a failed turn's Retry resends it) and the chat's harness id, when a record names it.
    private var promptSeq: Int?
    var harness: String?
    /// Harnesses with a login command (the catalog's `auth.login` or the health row's `login`, as the page's
    /// `chatLoginCommand` reads them): a refused credential's card leads with Sign in again for these.
    var logins: Set<String> = []
    /// Failed turns whose card still shows: the chat going on past them closes them (``recover()``), a new prompt makes
    /// them older (``AgentPaneMetalFailure/demote(_:opener:in:)``). Who opened the running turn.
    private var liveFailures: [AgentPaneMetalFailure.Turn] = []
    private var opener = AgentPaneMetalFailure.Turn.Opener.person
    /// For the timestamp lines (``AgentPaneMetalDates``): whether the chat's records start at its creation, whether a
    /// prompt came yet, the running turn's newest reply's time, and the last finished turn's answer's (ms).
    private var fromStart = false, prompted = false
    private var replyAt: Double?, answerAt: Double?
    /// "Today" and "Yesterday" for the lines, made the first time one shows and kept across rebuilds.
    private(set) var dayWords: [String]?

    init(opened: Set<String> = [], harness: String? = nil, dayWords: [String]? = nil) {
        self.opened = opened
        self.harness = harness
        self.dayWords = dayWords
    }

    /// One record (`{seq, dir, kind, msg}`, acpmux `SessionEvent`): the item changes it makes.
    mutating func take(_ record: [String: Any]) -> [Op] {
        let kind = record["kind"] as? String ?? ""
        let seq = record["seq"].map { "\($0)" } ?? UUID().uuidString
        let msg = record["msg"] as? [String: Any] ?? [:]
        let update = (msg["params"] as? [String: Any])?["update"] as? [String: Any]
        switch update?["sessionUpdate"] as? String ?? kind {
        case "created":
            // The chat's harness (the page's `summary.harness`): a failure card names it.
            if let named = msg["harness"] as? String { harness = named }
            fromStart = true
            return []
        case "user_message" where record["dir"] as? String == "mux":
            streaming = nil
            let delivered = AgentPaneMetalReceived.rows(msg, id: "u\(seq)", at: record["at"] as? Double)
            // The person's message into the running turn goes on in it, under its stretch's footer (``steered``).
            let steer = delivered == nil && msg["steer"] as? Bool == true && turn != nil
            var ops = steer ? steered(id: "u\(seq)", key: msg["promptId"] as? String ?? seq, seq: seq,
                                      at: record["at"] as? Double) : []
            if !steer {
                promptSeq = record["seq"] as? Int
                ops = endFooter().map { [$0] } ?? []
                opener = delivered.map { $0.notice ? .notice : .message } ?? .person
                ops += placeCards(after: AgentPaneMetalFailure.demote(&liveFailures, opener: opener, in: &items))
            }
            let date = steer ? nil : AgentPaneMetalDates.line(promptAt: record["at"] as? Double, first: !prompted, fromStart: fromStart,
                                                previousAnswerAt: answerAt).map { at in
                let words = dayWords ?? AgentPaneMetalDates.dayWords()
                dayWords = words
                return AgentPaneMetalDates.text(at, now: Date(), words: words)
            }
            prompted = true
            answerAt = nil
            // Another agent's message: a line its turn's fold takes as its first entry, never the person's bubble.
            if let delivered {
                received = items.count
                for (child, parent) in delivered.parents { nest(child, under: parent) }
                for row in delivered.items {
                    parts[row.id] = row
                    ops.append(add(shows(row.id) ? mark(row) : Self.stub(row)))
                }
                return ops
            }
            if let text = msg["text"] as? String, !text.isEmpty {
                ops.append(add(TranscriptItem(id: "u\(seq)", role: .user, kind: .text,
                                              title: date.map { MacAgentPaneMarks.date + $0 } ?? "", string: text)))
            }
            for (n, image) in (msg["images"] as? [[String: Any]] ?? []).enumerated() {
                let size = CGSize(width: image["width"] as? Double ?? 0, height: image["height"] as? Double ?? 0)
                ops.append(add(TranscriptItem(id: "u\(seq)-\(n)", role: .user, kind: .image,
                                              string: image["name"] as? String ?? "image", imageSize: size)))
            }
            return ops
        case "user_message_chunk":
            return chunk(update, role: .user, kind: .text, id: "u\(seq)")
        case "agent_message_chunk":
            let id = AgentPaneMetalReply.id(record, seq: seq, items: items)
            var ops = chunk(AgentPaneMetalReply.stamped(update, record), role: .assistant, kind: .text, id: id)
            if ops.contains(where: { if case .append = $0 { true } else { false } }) { replyAt = record["at"] as? Double }
            // The agent answering shows whatever cut an earlier turn is gone (turns.ts `wentOn`).
            if let text = (update?["content"] as? [String: Any])?["text"] as? String,
               text.contains(where: { !$0.isWhitespace }) { ops += recover() }
            return ops
        case "agent_thought_chunk":
            return chunk(update, role: .assistant, kind: .thought, id: "t\(seq)")
        case "tool_call", "tool_call_update":
            return tool(update ?? [:], seq: seq)
        case "turn_started" where record["dir"] as? String == "mux":
            streaming = nil
            turn = (received ?? items.count, record["at"] as? Double ?? 0)
            received = nil
            steers = []
            return []
        case "turn_result" where record["dir"] as? String == "mux":
            streaming = nil
            let wentOn = msg["status"] as? String == "completed" ? recover() : []
            return wentOn + fold(at: record["at"] as? Double ?? 0, result: msg, seq: seq)
        default:
            return []
        }
    }

    /// The finished turn as the React pane shows it (TurnRows.tsx): its work under one fold row (`Worked for Ns`,
    /// `Failed after Ns` or `Stopped after Ns`), then its last reply, an `Edited <file>` card per completed edit, and
    /// for a failed turn the error card and its retry row.
    private mutating func fold(at end: Double, result: [String: Any], seq: String) -> [Op] {
        guard let running = turn, running.start <= items.count else { return [] }
        turn = nil
        let shownCount = items.count
        // A turn the person's messages came into: the stretches they ended fold apart, the turn's fold takes the last.
        let last = foldStretches(running)
        // The rows as drawn shown (a closed message's words are stubs in `items`).
        let work = items[last.start...].map { parts[$0.id] ?? $0 }
        let reply = work.last.flatMap { $0.role == .assistant && $0.kind == .text && !AgentPaneMetalReceived.isPart($0) ? $0 : nil }
        answerAt = reply == nil ? nil : replyAt
        replyAt = nil
        let folded = reply == nil ? work : Array(work.dropLast())
        // A stretch after the person's message: from the message to the end (turns.ts `foldSegments`).
        let duration = last.at != running.at ? (end - last.at) / 1000
            : (result["durationMs"] as? Double).map { $0 / 1000 } ?? (end - running.at) / 1000
        let label = Self.durationLabel(duration)
        let status = result["status"] as? String
        let verb = switch status {
        case "failed": "Failed after"
        case "cancelled", "interrupted": "Stopped after"
        default: "Worked for"
        }
        // By the turn's end record, not its place: older records paged in above leave it the same row.
        let rowID = "fold-\(seq)"
        let hides = folded.contains { $0.kind != .thought }
        // A turn that did nothing to show (no reply, no calls) draws no "Worked for" (turns.ts: the row stands over
        // work, a reply, or a failed or stopped turn's time); its thoughts stay as they were.
        if reply == nil, !hides, status != "failed", status != "cancelled", status != "interrupted" {
            tools = [:]
            let room = TranscriptItem(id: "end-\(seq)", role: .assistant, kind: .tool, title: MacAgentPaneMarks.card + "end", text: [])
            let redrawn: [Op] = (running.start..<min(shownCount, items.count)).map { .replace($0, items[$0]) }
            return redrawn + (endFooter().map { [$0] } ?? []) + [add(room)]
        }
        // A turn with no reply: its closed fold draws no rule; one another agent's message started keeps a turn's
        // room over it (``MacAgentPaneMarks``).
        var row = TranscriptItem(id: rowID, role: .assistant, kind: .tool,
                                 title: (opener == .person ? "" : MacAgentPaneMarks.unprompted)
                                     + "\(verb) \(label)" + (reply == nil ? MacAgentPaneMarks.field : ""),
                                 status: hides ? .completed : .none, text: [])
        // A turn that only took another agent's message (and replied) keeps its fold open (turns.ts `promptOnly`).
        let promptOnly = work.first.map(AgentPaneMetalReceived.isReceived) == true
            && folded.dropFirst().allSatisfy { AgentPaneMetalReceived.isPart($0) || ($0.role == .assistant && $0.kind == .text) }
        if promptOnly { opensOpen.insert(rowID) }
        let open = opened.contains(rowID) || (promptOnly && !opened.contains("closed:" + rowID))
        if open { row.title += MacAgentPaneMarks.open }
        items.removeSubrange(last.start...)
        items.append(row)
        for row in folded where parents[row.id] == nil { nest(row.id, under: rowID) }
        for row in folded { parts[row.id] = row }
        folds[rowID] = (last.start, folded.map(mark))
        items += folded.map { shows($0.id) ? mark($0) : Self.stub($0) }
        if let reply { items.append(reply) }
        // The files the turn edited stay out of the fold, under the reply: one `Edited <file>` card each.
        for edit in folded where edit.kind == .diff && edit.status == .completed {
            let path = String(decoding: edit.text, as: UTF8.self).split(separator: "\n").dropFirst().first
                .map { String($0.dropFirst(6)) } ?? edit.title
            // A header block is laid out without its item's text: the card's counts ride in its title (unit separators).
            let lines = String(decoding: edit.text, as: UTF8.self).split(separator: "\n").dropFirst(2)
            let added = lines.filter { $0.hasPrefix("+") }.count, removed = lines.filter { $0.hasPrefix("-") }.count
            var card = edit
            card.id = "edit-\(edit.id)"
            // A line block sees only its own line: the file's path rides in the title too. The records do not say where in
            // its file an edit is, so its lines have no numbers.
            card.title = editTitle(["Edited \((path as NSString).lastPathComponent)", "+\(added)", "-\(removed)", "", "", path],
                                   id: card.id)
            items.append(mark(card))
        }
        // The reply's footer (Copy, Fork, Read aloud, More): only the chat's last reply shows it at rest, an older
        // one keeps its room (conversation.css `acpmux-row--final-footer`).
        let demoted = endFooter()
        let cardMark = MacAgentPaneMarks.card, field = MacAgentPaneMarks.field
        if status != "failed" {
            // Its row sits 24 under the reply's last line as under a code card, whose own 19 below already counts; a
            // turn that ended in its work gets its row too (TurnFooter: Copy, Fork, Timeline when it ran tools, More).
            let tail = reply.map { String(decoding: $0.text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            let pad = reply.map { items.last?.id == $0.id } == true && !(tail?.hasSuffix("```") == true || tail?.hasSuffix("~~~") == true)
            // With no reply, its room depends on the fold: `fold` closed, `pad` open (``toggle(_:)`` swaps them).
            // Under an edit card, `card` (React's icons 30 under the card).
            let room = items.last?.id.hasPrefix("edit-") == true ? ["card"] : reply == nil ? [open ? "pad" : "fold"] : pad ? ["pad"] : []
            // Such a turn with no reply has no footer in React (TurnFooter `promptOnly`): its room alone.
            let buttons = promptOnly && reply == nil ? [""] : Self.footerButtons(reply: reply, work: folded, seq: seq)
            items.append(TranscriptItem(id: "reply-footer-\(seq)", role: .assistant, kind: .tool,
                                        title: cardMark + (["footer"] + room + buttons)
                                            .joined(separator: field),
                                        text: []))
        }
        if status == "failed" {
            let agent = harness ?? result["agent"] as? String
            let didWork = work.contains { !AgentPaneMetalReceived.isReceived($0) && !AgentPaneMetalReceived.isPart($0) }
            var failed = AgentPaneMetalFailure.Turn(result: result, prompt: promptSeq, seq: seq, harness: agent,
                                                    canLogin: agent.map(logins.contains) ?? false, opener: opener,
                                                    didWork: didWork)
            failed.quiet = reply == nil && !hides && !folded.contains { $0.kind == .diff && $0.status == .completed }
            items += AgentPaneMetalFailure.items(failed).map { opened.contains("dismissed:" + $0.id) ? Self.stub($0) : mark($0) }
            placeCard(at: items.count - 2)
            liveFailures.append(failed)
        }
        // The chat's last footer carries the room the pane keeps under its last turn (its bottom inset).
        if let last = items.indices.last, items[last].title.hasPrefix(cardMark + "footer" + field) {
            items[last].title = items[last].title.replacingOccurrences(of: cardMark + "footer" + field,
                                                                       with: cardMark + "footer-end" + field)
        } else {
            // A turn with no footer (it ended on its fold or a row) keeps the same room under it.
            items.append(TranscriptItem(id: "end-\(seq)", role: .assistant, kind: .tool, title: cardMark + "end", text: []))
        }
        tools = [:]
        // As changes in place: the turn's rows from its first on are replaced (the fold row moved them down one),
        // the rest appended. No replay of the chat's records, and the reader keeps their place.
        var ops: [Op] = demoted.map { [$0] } ?? []
        for index in running.start..<min(shownCount, items.count) { ops.append(.replace(index, items[index])) }
        if items.count > shownCount { ops += items[shownCount...].map { .append($0) } }
        return ops
    }

    /// The chat's last footer goes back to how an older turn's draws (a reply's at rest, a failed turn's shown),
    /// without the bottom room (a turn without a footer drops its `end` room): a new prompt goes under it. The
    /// replace, when there was one.
    private mutating func endFooter() -> Op? {
        let cardMark = MacAgentPaneMarks.card, field = MacAgentPaneMarks.field
        if let index = items.lastIndex(where: { $0.title == cardMark + "end" }) {
            items[index] = Self.stub(items[index])
            return .replace(index, items[index])
        }
        guard let index = items.lastIndex(where: { $0.title.hasPrefix(cardMark + "footer-end" + field) }) else { return nil }
        let rest = items[index].id.hasPrefix("reply-footer-") ? "footer-rest" : "footer"
        items[index].title = items[index].title.replacingOccurrences(of: cardMark + "footer-end" + field,
                                                                     with: cardMark + rest + field)
        return .replace(index, items[index])
    }

    /// The chat went on past its failed turns: their cards go (``AgentPaneMetalFailure/recover(_:in:)``).
    private mutating func recover() -> [Op] {
        defer { liveFailures = [] }
        return AgentPaneMetalFailure.recover(liveFailures, in: &items)
    }

    /// `item` with the reader's open mark when they opened it (and its cards' flipped Wrap lines).
    func mark(_ item: TranscriptItem) -> TranscriptItem {
        var marked = item
        if item.kind == .tool { marked.title = shellTitle(item) }
        if item.kind == .text { marked.title = MacAgentPaneMarks.wrapTitle(item.title, cards: wrappedCards(item.id)) }
        guard opened.contains(item.id), !MacAgentPaneMarks.isOpenTitle(marked.title) else { return marked }
        marked.title += MacAgentPaneMarks.open
        return marked
    }

    /// A row of a closed fold: it keeps its place and draws nothing.
    static func stub(_ item: TranscriptItem) -> TranscriptItem {
        TranscriptItem(id: item.id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.hidden, text: [])
    }

    mutating func add(_ item: TranscriptItem) -> Op {
        var item = item
        if item.kind == .text, item.role != .user {
            item.title = MacAgentPaneMarks.wrapTitle(item.title, cards: wrappedCards(item.id))
        }
        items.append(item)
        return .append(item)
    }

    private mutating func chunk(_ update: [String: Any]?, role: TranscriptItem.Role, kind: TranscriptItem.Kind, id: String) -> [Op] {
        let content = update?["content"] as? [String: Any] ?? [:]
        if content["type"] as? String == "image", let data = content["data"] as? String {
            streaming = nil
            return [add(TranscriptItem(id: id, role: role, kind: .image, string: "image", imageSize: Self.imageSize(data))),
                    .image(id: id, base64: data)]
        }
        guard let text = content["text"] as? String, !text.isEmpty else { return [] }
        let meta = ((update?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])
        let segment = meta?["segment"] as? String
        if let last = items.last, let run = streaming, last.role == role, run.kind == kind,
           run.segment == nil || segment == nil || run.segment == segment {
            items[items.count - 1].text += Array(text.utf8)
            return [.appendText(Array(text.utf8))]
        }
        streaming = (kind, segment)
        return [add(TranscriptItem(id: id, role: role, kind: kind, string: text))]
    }

    private mutating func tool(_ update: [String: Any], seq: String) -> [Op] {
        streaming = nil
        let callID = update["toolCallId"] as? String ?? seq
        var call = tools[callID]?.call ?? [:]
        for (key, value) in update where !(value is NSNull) { call[key] = value }
        var ops: [Op] = []
        let item = Self.toolItem(call, id: "c\(callID)")
        if let known = tools[callID] {
            items[known.index] = mark(item)
            ops.append(.replace(known.index, mark(item)))
        } else {
            tools[callID] = (items.count, call)
            ops.append(add(mark(item)))
        }
        tools[callID]?.call = call
        if item.imageSize != .zero, let data = Self.imageData(call) { ops.append(.image(id: item.id, base64: data)) }
        return ops
    }
}
