import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// acpmux session records as Metal transcript items (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`): the same records the
/// React pane reduces, read from the frames the transport hands the page (``AgentPaneMetalFeed``).
///
/// | record (`kind`, `dir`) | item |
/// | --- | --- |
/// | `user_message` (mux), `user_message_chunk` | user `.text` (`msg.text`); each of `msg.images` an `.image` (size only) |
/// | `agent_message_chunk` | assistant `.text`; a chunk of the same reply segment streams into the newest item |
/// | `agent_thought_chunk` | assistant `.thought`, streamed the same way |
/// | `tool_call` | `.tool` (title, status, text output); `.diff` when its content has an ACP diff; an image it returned is the row's chip (`imageSize`), opening to the picture; a shell call (`kind: execute`) says what it did (``AgentPaneMetalCommandLabel``) and opens to its Shell card |
/// | `tool_call_update` | the same item, merged (status, title, content) and replaced |
/// | `turn_result`, `turn_started` (mux) | end the streamed run: the next chunk starts a new item |
/// | `turn_result` (mux) | the turn's work folds as the React pane folds it: one `Worked for Ns` row (a `.tool` item with no
///   text; `.completed` when it hides more than thoughts, drawn with a chevron), then the turn's last reply if it ended
///   on one, then an `Edited <file>` card (the `.diff` item, counts from its line diff) for each completed edit, then
///   its footer (Copy, Fork, Timeline when it ran tools, Read aloud with a reply, More) |
///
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
    /// The running turn: its first item and its start (ms).
    private var turn: (start: Int, at: Double)?
    /// The newest prompt's seq (a failed turn's Retry resends it) and the chat's harness id, when a record names it.
    private var promptSeq: Int?
    var harness: String?

    init(opened: Set<String> = [], harness: String? = nil) { self.opened = opened; self.harness = harness }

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
            return []
        case "user_message" where record["dir"] as? String == "mux":
            streaming = nil
            promptSeq = record["seq"] as? Int
            var ops: [Op] = endFooter().map { [$0] } ?? []
            if let text = msg["text"] as? String, !text.isEmpty {
                ops.append(add(TranscriptItem(id: "u\(seq)", role: .user, kind: .text, string: text)))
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
            return chunk(update, role: .assistant, kind: .text, id: "a\(seq)")
        case "agent_thought_chunk":
            return chunk(update, role: .assistant, kind: .thought, id: "t\(seq)")
        case "tool_call", "tool_call_update":
            return tool(update ?? [:], seq: seq)
        case "turn_started" where record["dir"] as? String == "mux":
            streaming = nil
            turn = (items.count, record["at"] as? Double ?? 0)
            return []
        case "turn_result" where record["dir"] as? String == "mux":
            streaming = nil
            return fold(at: record["at"] as? Double ?? 0, result: msg, seq: seq)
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
        let folded = reply == nil ? work : Array(work.dropLast())
        let duration = (result["durationMs"] as? Double).map { $0 / 1000 } ?? (end - running.at) / 1000
        let seconds = max(0, Int(duration.rounded()))
        let label = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
        let status = result["status"] as? String
        let verb = switch status {
        case "failed": "Failed after"
        case "cancelled", "interrupted": "Stopped after"
        default: "Worked for"
        }
        let rowID = "fold-\(running.start)"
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
        let open = opened.contains(rowID)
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
            card.title = "Edited \((path as NSString).lastPathComponent)\u{1F}+\(added)\u{1F}-\(removed)"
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
            let buttons = [reply.map { "copy:\($0.id)=action.copy" } ?? "copy-turn=action.copy", "fork:\(seq)=agent.fork"]
                + (folded.contains { $0.kind == .tool || $0.kind == .diff } ? ["timeline=time.waiting"] : [])
                + (reply.map { ["speak:\($0.id)=media.audio", "more:\($0.id)=action.more"] } ?? ["more=action.more"])
            items.append(TranscriptItem(id: "reply-footer-\(seq)", role: .assistant, kind: .tool,
                                        title: cardMark + (["footer"] + (pad ? ["pad"] : []) + buttons).joined(separator: field),
                                        text: []))
        }
        if status == "failed" {
            items += AgentPaneMetalFailure.items(result, prompt: promptSeq, turn: seq,
                                                 harness: harness ?? result["agent"] as? String)
                .map { opened.contains("dismissed:" + $0.id) ? Self.stub($0) : mark($0) }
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

    /// `item` with the reader's open mark when they opened it.
    private func mark(_ item: TranscriptItem) -> TranscriptItem {
        guard opened.contains(item.id), !MacAgentPaneMarks.isOpenTitle(item.title) else { return item }
        var marked = item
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
            items[index].title = opened.contains(id) ? MacAgentPaneMarks.wrapped : ""
            return [.replace(index, items[index])]
        }
        if id.hasPrefix("dismissed:") {
            opened.insert(id)
            let cardID = String(id.dropFirst("dismissed:".count))
            guard let index = items.firstIndex(where: { $0.id == cardID }) else { return [] }
            items[index] = Self.stub(items[index])
            return [.replace(index, items[index])]
        }
        let open = !opened.contains(id)
        if open { opened.insert(id) } else { opened.remove(id) }
        var ops: [Op] = []
        if let fold = folds[id] {
            for (offset, row) in fold.work.enumerated() where fold.row + 1 + offset < items.count {
                let item = open ? mark(row) : Self.stub(row)
                items[fold.row + 1 + offset] = item
                ops.append(.replace(fold.row + 1 + offset, item))
            }
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return ops }
        var item = items[index]
        item.title = MacAgentPaneMarks.plainTitle(item.title) + (open ? MacAgentPaneMarks.open : "")
        items[index] = item
        ops.insert(.replace(index, item), at: 0)
        return ops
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

    static func toolItem(_ call: [String: Any], id: String) -> TranscriptItem {
        var title = call["title"] as? String ?? call["kind"] as? String ?? "Tool"
        // A read is labelled by the file it read (ToolRow.tsx: "Read /home/dev/cmux/screenshot.png").
        if call["kind"] as? String == "read",
           let path = ((call["locations"] as? [[String: Any]])?.first?["path"] as? String)
            ?? ((call["rawInput"] as? [String: Any])?["file_path"] as? String) {
            title = "Read " + path
        }
        let status: TranscriptItem.Status = switch call["status"] as? String {
        case "completed": .completed
        case "failed": .failed
        default: .running
        }
        // A shell call: its command for the opened Shell card and the pane's words for the row (CommandRow.tsx).
        let input = call["rawInput"] as? [String: Any]
        if call["kind"] as? String == "execute", let command = shellCommand(input?["command"]) {
            let said = status == .running ? command
                : AgentPaneMetalCommandLabel.said(command: command, description: input?["description"] as? String,
                                                  succeeded: status == .completed)
            title = "Run `\(command)`" + MacAgentPaneMarks.field + said
        }
        let content = call["content"] as? [[String: Any]] ?? []
        if let diff = content.first(where: { $0["type"] as? String == "diff" }) {
            return TranscriptItem(id: id, role: .assistant, kind: .diff, title: title, status: status,
                                  string: unifiedDiff(path: diff["path"] as? String ?? "",
                                                      old: diff["oldText"] as? String ?? "",
                                                      new: diff["newText"] as? String ?? ""))
        }
        // A call that returned a picture stays its row, with the picture as the row's chip (``MacAgentPanePresenter``).
        if let data = imageData(call) {
            return TranscriptItem(id: id, role: .assistant, kind: .tool, title: title, status: status,
                                  string: "", imageSize: imageSize(data))
        }
        var output = content.compactMap { block -> String? in
            ((block["content"] as? [String: Any])?["text"] as? String)
        }.joined(separator: "\n")
        if output.isEmpty, let raw = call["rawOutput"] as? [String: Any] {
            output = raw["stdout"] as? String ?? raw["output"] as? String ?? ""
        }
        return TranscriptItem(id: id, role: .assistant, kind: .tool, title: title, status: status, string: output)
    }

    /// The command line a shell call ran (toolItems.ts `shellCommand`): a string, or an argv whose `sh -c` script
    /// shows as the script.
    static func shellCommand(_ command: Any?) -> String? {
        if let command = command as? String { return command }
        guard let argv = command as? [String], let program = argv.first else { return nil }
        if argv.count == 3, ["sh", "bash", "zsh", "dash", "fish"].contains((program as NSString).lastPathComponent),
           argv[1] == "-c" || argv[1] == "-lc" { return argv[2] }
        return argv.map { $0.range(of: #"^[\w@%+=:,./-]+$"#, options: .regularExpression) != nil ? $0
            : "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    static func imageData(_ call: [String: Any]) -> String? {
        for block in call["content"] as? [[String: Any]] ?? [] {
            if let inner = block["content"] as? [String: Any], inner["type"] as? String == "image",
               let data = inner["data"] as? String { return data }
        }
        return nil
    }

    /// The pixel size in a base64 PNG's IHDR (its first 24 bytes), else zero.
    static func imageSize(_ base64: String) -> CGSize {
        guard let head = Data(base64Encoded: String(base64.prefix(32))), head.count >= 24,
              head.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return .zero }
        let int = { (at: Int) in head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        return CGSize(width: int(16), height: int(20))
    }

    /// An ACP diff (`oldText`, `newText`) as unified hunks of a line diff (longest common subsequence, 3 lines of
    /// context), as the React pane counts and draws it. Past 4M line pairs: one hunk, the common head and tail as
    /// context and the middle removed then added.
    static func unifiedDiff(path: String, old: String, new: String) -> String {
        let a = old.split(separator: "\n", omittingEmptySubsequences: false)
        let b = new.split(separator: "\n", omittingEmptySubsequences: false)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let midA = Array(a[head..<(a.count - tail)]), midB = Array(b[head..<(b.count - tail)])
        // Every line marked: " " kept, "-" removed, "+" added, with its old and new line numbers.
        var marked: [(mark: Character, text: Substring)] = a[..<head].map { (" ", $0) }
        if midA.count * midB.count <= 4_000_000 {
            let n = midA.count, m = midB.count
            var lcs = [Int32](repeating: 0, count: (n + 1) * (m + 1))
            if n > 0, m > 0 {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for j in stride(from: m - 1, through: 0, by: -1) {
                        lcs[i * (m + 1) + j] = midA[i] == midB[j] ? lcs[(i + 1) * (m + 1) + j + 1] + 1
                            : max(lcs[(i + 1) * (m + 1) + j], lcs[i * (m + 1) + j + 1])
                    }
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n, j < m, midA[i] == midB[j] { marked.append((" ", midA[i])); i += 1; j += 1 }
                else if j < m, i == n || lcs[i * (m + 1) + j + 1] >= lcs[(i + 1) * (m + 1) + j] { marked.append(("+", midB[j])); j += 1 }
                else { marked.append(("-", midA[i])); i += 1 }
            }
        } else {
            marked += midA.map { ("-", $0) } + midB.map { ("+", $0) }
        }
        marked += a[(a.count - tail)...].map { (" ", $0) }
        var lines = ["--- a/\(path)", "+++ b/\(path)"]
        let changed = marked.indices.filter { marked[$0].mark != " " }
        var k = 0
        while k < changed.count {
            // One hunk: changes no more than 6 kept lines apart, with 3 lines of context each side.
            var last = k
            while last + 1 < changed.count, changed[last + 1] - changed[last] <= 7 { last += 1 }
            let from = max(0, changed[k] - 3), to = min(marked.count, changed[last] + 4)
            let before = marked[..<from], span = marked[from..<to]
            let oldStart = before.filter { $0.mark != "+" }.count + 1, newStart = before.filter { $0.mark != "-" }.count + 1
            lines.append("@@ -\(oldStart),\(span.filter { $0.mark != "+" }.count) +\(newStart),\(span.filter { $0.mark != "-" }.count) @@")
            lines += span.map { "\($0.mark)\($0.text)" }
            k = last + 1
        }
        return lines.joined(separator: "\n")
    }
}
