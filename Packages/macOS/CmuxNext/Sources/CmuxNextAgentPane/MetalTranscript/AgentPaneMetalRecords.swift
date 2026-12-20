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
/// | `tool_call` | `.tool` (title, status, text output); `.diff` when its content has an ACP diff; `.image` for an image |
/// | `tool_call_update` | the same item, merged (status, title, content) and replaced |
/// | `turn_result`, `turn_started` (mux) | end the streamed run: the next chunk starts a new item |
/// | `turn_result` (mux) | the turn's work folds as the React pane folds it: one `Worked for Ns` row (a `.tool` item with no
///   text; `.completed` when it hides more than thoughts, drawn with a chevron), then the turn's last reply if it ended
///   on one, then an `Edited <file>` card (the `.diff` item, counts from its line diff) for each completed edit |
///
/// Skipped: plans, mode and command updates, permissions, notices, subagent trees, hidden rows and steers.
nonisolated struct AgentPaneMetalRecords {
    enum Op: Sendable {
        case append(TranscriptItem)
        case appendText([UInt8])
        case replace(Int, TranscriptItem)
        case image(id: String, base64: String)
        /// The items changed in place (a turn's work folded): the feed rebuilds them from every record.
        case rebuild
    }

    private(set) var items: [TranscriptItem] = []
    /// Tool call id to item index, and the call's fields merged so far.
    private var tools: [String: (index: Int, call: [String: Any])] = [:]
    /// The newest item takes text chunks of this kind and segment.
    private var streaming: (kind: TranscriptItem.Kind, segment: String?)?
    /// The running turn: its first item and its start (ms).
    private var turn: (start: Int, at: Double)?

    /// One record (`{seq, dir, kind, msg}`, acpmux `SessionEvent`): the item changes it makes.
    mutating func take(_ record: [String: Any]) -> [Op] {
        let kind = record["kind"] as? String ?? ""
        let seq = record["seq"].map { "\($0)" } ?? UUID().uuidString
        let msg = record["msg"] as? [String: Any] ?? [:]
        let update = (msg["params"] as? [String: Any])?["update"] as? [String: Any]
        switch update?["sessionUpdate"] as? String ?? kind {
        case "user_message" where record["dir"] as? String == "mux":
            streaming = nil
            var ops: [Op] = []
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
            return fold(at: record["at"] as? Double ?? 0)
        default:
            return []
        }
    }

    /// The finished turn as the React pane shows it: its work under one `Worked for` row, then its last reply.
    private mutating func fold(at end: Double) -> [Op] {
        guard let running = turn, running.start <= items.count else { return [] }
        turn = nil
        let work = Array(items[running.start...])
        let reply = work.last.flatMap { $0.role == .assistant && $0.kind == .text ? $0 : nil }
        let folded = reply == nil ? work : Array(work.dropLast())
        let seconds = max(0, Int(((end - running.at) / 1000).rounded()))
        let label = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
        let row = TranscriptItem(id: "fold-\(running.start)", role: .assistant, kind: .tool, title: "Worked for \(label)",
                                 status: folded.contains { $0.kind != .thought } ? .completed : .none, text: [])
        items.removeSubrange(running.start...)
        items.append(row)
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
            items.append(card)
        }
        tools = [:]
        return [.rebuild]
    }

    private mutating func add(_ item: TranscriptItem) -> Op {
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
            items[known.index] = item
            ops.append(.replace(known.index, item))
        } else {
            tools[callID] = (items.count, call)
            ops.append(add(item))
        }
        tools[callID]?.call = call
        if item.kind == .image, let data = Self.imageData(call) { ops.append(.image(id: item.id, base64: data)) }
        return ops
    }

    static func toolItem(_ call: [String: Any], id: String) -> TranscriptItem {
        let title = call["title"] as? String ?? call["kind"] as? String ?? "Tool"
        let status: TranscriptItem.Status = switch call["status"] as? String {
        case "completed": .completed
        case "failed": .failed
        default: .running
        }
        let content = call["content"] as? [[String: Any]] ?? []
        if let diff = content.first(where: { $0["type"] as? String == "diff" }) {
            return TranscriptItem(id: id, role: .assistant, kind: .diff, title: title, status: status,
                                  string: unifiedDiff(path: diff["path"] as? String ?? "",
                                                      old: diff["oldText"] as? String ?? "",
                                                      new: diff["newText"] as? String ?? ""))
        }
        if let data = imageData(call) {
            return TranscriptItem(id: id, role: .assistant, kind: .image, title: title, status: status,
                                  string: title, imageSize: imageSize(data))
        }
        var output = content.compactMap { block -> String? in
            ((block["content"] as? [String: Any])?["text"] as? String)
        }.joined(separator: "\n")
        if output.isEmpty, let raw = call["rawOutput"] as? [String: Any] {
            output = raw["stdout"] as? String ?? raw["output"] as? String ?? ""
        }
        return TranscriptItem(id: id, role: .assistant, kind: .tool, title: title, status: status, string: output)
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
