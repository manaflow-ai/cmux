import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// acpmux session records as Metal transcript items (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`): the same records the
/// React pane reduces, read from the frames the transport hands the page (``AgentPaneMetalFeed``).
///
/// | record (`kind`, `dir`) | item |
/// | --- | --- |
/// | `user_message` (mux), `user_message_chunk` | user `.text` (`msg.text`); each of `msg.images` an `.image` (size only) |
/// | `user_message` with `_meta.provenance.kind: agent_message` | another agent's message: a line in its turn's fold (``AgentPaneMetalReceived``) |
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
///   model menu, Fork) |
/// | `turn_result` `status: cancelled`/`interrupted` | the fold reads `Stopped after Ns` |
///
/// A fold, a tool row or an edit card the reader opens (`toggle`) opens in place: a closed fold's rows stay in the
/// list as empty stubs (``MacAgentPaneMarks``), so opening it replaces each row and the reader keeps their place.
///
/// Skipped: plans (acpmux drops them), mode and command updates, permission and question cards, next-step cards,
/// compaction notes, subagent trees, attachment chips other than images, hidden rows and steers.
nonisolated struct AgentPaneMetalRecords {
    enum Op: Sendable {
        case append(TranscriptItem)
        case appendText([UInt8])
        case replace(Int, TranscriptItem)
        case image(id: String, base64: String)
        /// The items changed in ways the other ops do not say: the feed rebuilds them from every record.
        case rebuild
    }

    private(set) var items: [TranscriptItem] = []
    /// Rows the reader opened (folds, tool rows, edit cards), by item id. The feed keeps them across rebuilds.
    private(set) var opened: Set<String>
    /// Each fold's row index and its work as drawn open (`MacAgentPaneMarks.hidden` stubs stand in while closed).
    private var folds: [String: (row: Int, work: [TranscriptItem])] = [:]
    /// Tool call id to item index, and the call's fields merged so far.
    private var tools: [String: (index: Int, call: [String: Any])] = [:]
    /// The newest item takes text chunks of this kind and segment.
    private var streaming: (kind: TranscriptItem.Kind, segment: String?)?
    /// The running turn: its first item and its start (ms); another agent's message that starts the next turn.
    private var turn: (start: Int, at: Double)?
    private var received: Int?
    /// Folds that draw open until the reader closes them (`closed:<fold>` in `opened`): a turn that only took a message.
    private var opensOpen: Set<String> = []
    /// The newest prompt's seq (a failed turn's Retry resends it) and the chat's harness id, when a record names it.
    private var promptSeq: Int?
    var harness: String?
    /// Harnesses with a login command (the catalog's `auth.login` or the health row's `login`, as the page's
    /// `chatLoginCommand` reads them): a refused credential's card leads with Sign in again for these.
    var logins: Set<String> = []
    /// Failed turns whose card still shows (their card's and footer's ids, and whether the turn showed nothing but its
    /// prompt): the chat going on past them closes them (``recover()``).
    private var liveFailures: [(card: String, footer: String, quiet: Bool)] = []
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
            promptSeq = record["seq"] as? Int
            var ops: [Op] = endFooter().map { [$0] } ?? []
            let date = AgentPaneMetalDates.line(promptAt: record["at"] as? Double, first: !prompted, fromStart: fromStart,
                                                previousAnswerAt: answerAt).map { at in
                let words = dayWords ?? AgentPaneMetalDates.dayWords()
                dayWords = words
                return AgentPaneMetalDates.text(at, now: Date(), words: words)
            }
            prompted = true
            answerAt = nil
            // Another agent's message: a line its turn's fold takes as its first entry, never the person's bubble.
            if let line = AgentPaneMetalReceived.item(msg, id: "u\(seq)") {
                received = items.count
                return ops + [add(mark(line))]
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
        let work = Array(items[running.start...])
        let reply = work.last.flatMap { $0.role == .assistant && $0.kind == .text ? $0 : nil }
        answerAt = reply == nil ? nil : replyAt
        replyAt = nil
        let folded = reply == nil ? work : Array(work.dropLast())
        let duration = (result["durationMs"] as? Double).map { $0 / 1000 } ?? (end - running.at) / 1000
        // formatDuration (turns.ts): whole seconds, floored.
        let seconds = max(0, Int(duration.rounded(.down)))
        let label = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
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
            let ops: [Op] = (endFooter().map { [$0] } ?? []) + [add(room)]
            return ops
        }
        // A turn with no reply: its closed fold draws no rule (``MacAgentPaneMarks``).
        var row = TranscriptItem(id: rowID, role: .assistant, kind: .tool,
                                 title: "\(verb) \(label)" + (reply == nil ? MacAgentPaneMarks.field : ""),
                                 status: hides ? .completed : .none, text: [])
        // A turn that only took another agent's message (and replied) keeps its fold open (turns.ts `promptOnly`).
        let promptOnly = work.first.map(AgentPaneMetalReceived.isReceived) == true
            && folded.dropFirst().allSatisfy { $0.role == .assistant && $0.kind == .text }
        if promptOnly { opensOpen.insert(rowID) }
        let open = opened.contains(rowID) || (promptOnly && !opened.contains("closed:" + rowID))
        if open { row.title += MacAgentPaneMarks.open }
        items.removeSubrange(running.start...)
        items.append(row)
        let shown = folded.map(mark)
        folds[rowID] = (running.start, shown)
        items += open ? shown : shown.map(Self.stub)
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
            // A line block sees only its own line: the file's path and first hunk header ride in the title too.
            let hunk = lines.first { $0.hasPrefix("@@") }.map(String.init) ?? ""
            card.title = editTitle(["Edited \((path as NSString).lastPathComponent)", "+\(added)", "-\(removed)", "", hunk, path],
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
            let buttons = promptOnly && reply == nil ? [""]
                : [reply.map { "copy:\($0.id)=action.copy" } ?? "copy-turn=action.copy", "fork:\(seq)=agent.fork"]
                    + (folded.contains { $0.kind == .tool || $0.kind == .diff } ? ["timeline=time.waiting"] : [])
                    + (reply.map { ["speak:\($0.id)=media.audio", "more:\($0.id)=action.more"] } ?? ["more=action.more"])
            items.append(TranscriptItem(id: "reply-footer-\(seq)", role: .assistant, kind: .tool,
                                        title: cardMark + (["footer"] + room + buttons)
                                            .joined(separator: field),
                                        text: []))
        }
        if status == "failed" {
            let agent = harness ?? result["agent"] as? String
            let failure = AgentPaneMetalFailure.items(result, prompt: promptSeq, turn: seq, harness: agent,
                                                      canLogin: agent.map(logins.contains) ?? false)
            items += failure.map { opened.contains("dismissed:" + $0.id) ? Self.stub($0) : mark($0) }
            if failure.count == 2 {
                let quiet = reply == nil && !hides && !folded.contains { $0.kind == .diff && $0.status == .completed }
                liveFailures.append((failure[0].id, failure[1].id, quiet))
            }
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

    /// `item` with the reader's open mark when they opened it (and a Shell card's flipped Wrap lines).
    private func mark(_ item: TranscriptItem) -> TranscriptItem {
        var marked = item
        if item.kind == .tool { marked.title = shellTitle(item) }
        guard opened.contains(item.id), !MacAgentPaneMarks.isOpenTitle(marked.title) else { return marked }
        marked.title += MacAgentPaneMarks.open
        return marked
    }

    /// A row of a closed fold: it keeps its place and draws nothing.
    private static func stub(_ item: TranscriptItem) -> TranscriptItem {
        TranscriptItem(id: item.id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.hidden, text: [])
    }

    /// The reader pressed a fold, a tool row or an edit card (`toggle`): it opens or closes in place, each changed
    /// row a replace, so the reader keeps their place.
    mutating func toggle(_ id: String) -> [Op] {
        // The error card's ×: the card closes for good (its place kept, as a stub).
        // A message's code Wrap lines: its fences wrap (the pane keeps it per block; here per message).
        if id.hasPrefix("wrap:") {
            let itemID = String(id.dropFirst("wrap:".count))
            if opened.contains(id) { opened.remove(id) } else { opened.insert(id) }
            guard let index = items.firstIndex(where: { $0.id == itemID }) else { return [] }
            // A Shell card's Wrap lines flips its output (a flag in the call's title); a message's wraps its code.
            items[index].title = items[index].kind == .tool ? shellTitle(items[index])
                : opened.contains(id) ? MacAgentPaneMarks.wrapped : ""
            return [.replace(index, items[index])]
        }
        // An edit card's file row (fold the file to its row) and its Wrap lines: the card's flags (``editTitle``).
        if id.hasPrefix("file:") || id.hasPrefix("wrapdiff:") { return toggleEdit(id) }
        if id.hasPrefix("dismissed:") {
            opened.insert(id)
            let cardID = String(id.dropFirst("dismissed:".count))
            guard let index = items.firstIndex(where: { $0.id == cardID }) else { return [] }
            items[index] = Self.stub(items[index])
            return [.replace(index, items[index])]
        }
        let open = opensOpen.contains(id) ? opened.contains("closed:" + id) : !opened.contains(id)
        let key = opensOpen.contains(id) ? "closed:" + id : id
        if opened.contains(key) { opened.remove(key) } else { opened.insert(key) }
        var ops: [Op] = []
        if let fold = folds[id] {
            for (offset, row) in fold.work.enumerated() where fold.row + 1 + offset < items.count {
                let item = open ? mark(row) : Self.stub(row)
                items[fold.row + 1 + offset] = item
                ops.append(.replace(fold.row + 1 + offset, item))
            }
            // A reply-less turn's footer sits under its fold closed, under its rows open.
            let footer = fold.row + 1 + fold.work.count, field = MacAgentPaneMarks.field
            if footer < items.count, items[footer].id.hasPrefix("reply-footer-") {
                let (from, to) = open ? ("fold", "pad") : ("pad", "fold")
                items[footer].title = items[footer].title.replacingOccurrences(of: field + from + field, with: field + to + field)
                ops.append(.replace(footer, items[footer]))
            }
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return ops }
        var item = items[index]
        item.title = MacAgentPaneMarks.plainTitle(item.title) + (open ? MacAgentPaneMarks.open : "")
        items[index] = item
        ops.insert(.replace(index, item), at: 0)
        return ops
    }

    /// The reader pressed an opened card's file row (`file:<card>`) or its Wrap lines (`wrapdiff:<card>`): the card's
    /// flags change in place, its open mark kept.
    private mutating func toggleEdit(_ id: String) -> [Op] {
        if opened.contains(id) { opened.remove(id) } else { opened.insert(id) }
        let cardID = String(id.split(separator: ":", maxSplits: 1).last ?? "")
        guard let index = items.firstIndex(where: { $0.id == cardID }) else { return [] }
        let open = MacAgentPaneMarks.isOpenTitle(items[index].title)
        let fields = MacAgentPaneMarks.plainTitle(items[index].title).split(separator: Character(MacAgentPaneMarks.field),
                                                                            omittingEmptySubsequences: false).map(String.init)
        items[index].title = editTitle(fields, id: cardID) + (open ? MacAgentPaneMarks.open : "")
        return [.replace(index, items[index])]
    }

    private mutating func add(_ item: TranscriptItem) -> Op {
        var item = item
        if item.kind == .text, opened.contains("wrap:" + item.id) { item.title = MacAgentPaneMarks.wrapped }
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
