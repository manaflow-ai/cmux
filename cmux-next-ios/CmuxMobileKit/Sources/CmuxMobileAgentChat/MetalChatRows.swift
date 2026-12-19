// DEBUG and Demo builds only: the Metal transcript prototype (CmuxMetalTranscript) behind `chat.metal`.
#if DEBUG && os(iOS)
import CmuxMetalTranscript
import CmuxMobileDiff
import Foundation

/// The chat's rows (`ChatTranscriptBuilder`, the same rows the UIKit list draws) as the Metal transcript's items.
///
/// One item per row, keyed by the row's id, except an answer: its block rows (one per markdown block in the UIKit
/// list) are one text item holding the whole message, since the Metal document splits markdown into blocks itself
/// and a streamed token then appends to the newest item (`appendText`) instead of replacing a row.
///
/// | Row | Item |
/// | --- | --- |
/// | session line | assistant `thought`, the line's words (`session-start`) |
/// | prompt | user `text`; each image attachment a user `image` item before it; file names as a last line |
/// | another agent's message, steer | user `text` (the sender's name, then the message) |
/// | Chief context | user `thought` |
/// | answer blocks | one assistant `text` with the message's markdown |
/// | thought | assistant `thought`, title "Thinking" (live) or "Thought" |
/// | tool, tool group, worked line | assistant `tool` with no output (the UIKit row is one closed line): title is the verb and object, `status` |
/// | edit | one assistant `diff` per file: the file path, its snippet lines (12 changed lines, 1 of context, as the UIKit card) |
/// | edited files | assistant `tool`, "N files changed" |
/// | permission, question, next step, who else | assistant `tool` (running while it waits) or `text` |
/// | working, stopped, failed | assistant `tool` (running, none, failed) |
/// | notice, background line, subagent pill and footer | assistant `tool`, one line |
/// | action row | skipped: the Metal transcript has no buttons yet |
enum MetalChatRows {
    /// What made an item, compared before converting again (strings from unchanged turns share storage, so equal
    /// sources compare in constant time).
    enum Source: Equatable {
        case row(ChatRow.Kind)
        case message(String)
        case image(String, Int)
    }

    struct Entry {
        var source: Source
        var item: TranscriptItem
    }

    /// The items for `rows` (in order), reusing `memo`'s items whose source did not change.
    @MainActor
    static func items(_ turns: [ChatTurnRows], messages: [String: String], memo: inout [String: Entry]) -> [TranscriptItem] {
        var out: [TranscriptItem] = []
        var seen: Set<String> = []
        func emit(_ id: String, _ source: Source, _ make: () -> TranscriptItem?) {
            guard !seen.contains(id) else { return }
            seen.insert(id)
            if let entry = memo[id], entry.source == source {
                out.append(entry.item)
                return
            }
            guard let item = make() else { return }
            memo[id] = Entry(source: source, item: item)
            out.append(item)
        }
        for turn in turns {
            for row in turn.rows {
                switch row.kind {
                case .block(let messageID, _):
                    let markdown = messages[messageID] ?? ""
                    emit("m-\(messageID)", .message(markdown)) {
                        TranscriptItem(id: "m-\(messageID)", role: .assistant, kind: .text, string: markdown)
                    }
                case .prompt(_, let attachments, _, _), .incoming(_, let attachments, _):
                    for attachment in attachments where attachment.kind == .image {
                        let id = "img-\(attachment.id)"
                        emit(id, .image(attachment.id, attachment.data?.count ?? 0)) {
                            TranscriptItem(id: id, role: .user, kind: .image, string: attachment.name,
                                           imageSize: MetalChatImages.pixelSize(attachment) ?? CGSize(width: 200, height: 150))
                        }
                    }
                    emit(row.id, .row(row.kind)) { item(row) }
                case .edit(let call, let files):
                    if let files, !files.isEmpty {
                        for (index, preview) in files.enumerated() {
                            let id = "\(row.id)#\(index)"
                            emit(id, .row(row.kind)) { diff(id: id, preview: preview, call: call) }
                        }
                    } else {
                        emit(row.id, .row(row.kind)) { item(row) }
                    }
                default:
                    emit(row.id, .row(row.kind)) { item(row) }
                }
            }
        }
        if memo.count > seen.count + 64 { memo = memo.filter { seen.contains($0.key) } }
        return out
    }

    /// Every message's markdown in `turns`, by its id (the key the answer's block rows carry).
    static func messages(_ turns: [AgentTurn]) -> [String: String] {
        var out: [String: String] = [:]
        for turn in turns {
            for case .message(let id, let markdown) in turn.items { out[id] = markdown }
        }
        return out
    }

    static func status(_ call: ACPToolCall) -> TranscriptItem.Status {
        switch call.status {
        case .pending, .inProgress: .running
        case .completed: .completed
        case .failed: .failed
        }
    }

    private static func tool(_ row: ChatRow, _ title: String, _ status: TranscriptItem.Status = .none,
                             text: String = "") -> TranscriptItem {
        TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: title, status: status, string: text)
    }

    private static func toolTitle(_ call: ACPToolCall) -> String {
        let (verb, object) = ToolWording().verb(call)
        guard let object, !object.isEmpty else { return verb }
        return "\(verb) \(object)"
    }

    /// One row's item (answers and edit files go through `items`).
    static func item(_ row: ChatRow) -> TranscriptItem? {
        switch row.kind {
        case .sessionStart(let date, let earlier):
            return TranscriptItem(id: row.id, role: .assistant, kind: .thought, string: ChatRow.sessionLine(date, earlier: earlier))
        case .prompt(let text, let attachments, _, _):
            let files = attachments.filter { $0.kind == .file }.map(\.name)
            let body = files.isEmpty ? text : text + "\n\n" + files.joined(separator: "\n")
            return TranscriptItem(id: row.id, role: .user, kind: .text, string: body)
        case .chiefContext(let text, _):
            return TranscriptItem(id: row.id, role: .user, kind: .thought, string: text)
        case .incoming(let incoming, _, _):
            let body = incoming.messages.map { "**\($0.sender)**\n\n\($0.text)" }.joined(separator: "\n\n")
            return TranscriptItem(id: row.id, role: .user, kind: .text, string: body)
        case .steer(let message):
            let body = message.incoming.map { $0.messages.map { "**\($0.sender)**\n\n\($0.text)" }.joined(separator: "\n\n") } ?? message.text
            return TranscriptItem(id: row.id, role: .user, kind: .text, string: body)
        case .block:
            return nil
        case .thought(let text, let isLive):
            return TranscriptItem(id: row.id, role: .assistant, kind: .thought, title: isLive ? "Thinking" : "Thought",
                                  status: isLive ? .running : .none, string: text)
        case .worked(let line):
            return tool(row, line.label)
        case .tool(let call):
            return tool(row, toolTitle(call), status(call))
        case .toolGroup(let calls, let running):
            let anyRunning = running && calls.contains(where: \.isRunning)
            let failed = calls.contains { $0.status == .failed }
            return tool(row, MacToolRun.label(calls), anyRunning ? .running : (failed ? .failed : .completed))
        case .edit(let call, _):
            return tool(row, toolTitle(call), status(call))
        case .permission(let record, _):
            let waiting = record.resolution == nil
            return tool(row, "Allow \(record.request.toolCall.title)?", waiting ? .running : .completed)
        case .question(let question):
            let text = question.items.map(\.prompt).joined(separator: "\n\n")
            return TranscriptItem(id: row.id, role: .assistant, kind: .text, string: text)
        case .subagents(let ids):
            return tool(row, ids.count == 1 ? "Started a subagent" : "Started \(ids.count) subagents", .completed)
        case .working(let label, _):
            return tool(row, label, .running)
        case .editedFiles(let changes):
            let count = changes.files.count
            return tool(row, "\(count) file\(count == 1 ? "" : "s") changed +\(changes.additions) \u{2212}\(changes.deletions)")
        case .stopped:
            return tool(row, "Stopped")
        case .failed(_, let error):
            return tool(row, "Something went wrong", .failed, text: error ?? "")
        case .actions:
            return nil
        case .nextStep(let ask, let answer, _):
            let text = [ask.question, answer.map { "\u{2192} \($0)" }].compactMap { $0 }.joined(separator: "\n\n")
            return TranscriptItem(id: row.id, role: .assistant, kind: .text, string: text)
        case .whoElse(_, let call):
            return tool(row, "Checked who else is working on \(call.files.count) file\(call.files.count == 1 ? "" : "s")", .completed)
        case .notice(let notice):
            return tool(row, notice.text)
        case .backgroundLine(let line):
            return tool(row, "Background task finished: \(line.end.task)", line.running ? .running : (line.end.failed ? .failed : .none))
        case .subagentOf(let parent):
            return tool(row, "Subagent of \(parent)")
        case .subagentFooter(let footer):
            return tool(row, footer.action ?? "Subagent")
        }
    }

    /// An edited file's snippet as a unified diff (`+`, `-`, space), the lines the UIKit card shows.
    static func diff(id: String, preview: ChatDiffCache.EditPreview, call: ACPToolCall) -> TranscriptItem {
        var text = ""
        for line in preview.short.lines {
            switch line.kind {
            case .added: text += "+"
            case .removed: text += "-"
            case .context: text += " "
            }
            text += line.text
            text += "\n"
        }
        if preview.short.remaining > 0 { text += "@@ \(preview.short.remaining) more lines\n" }
        if text.hasSuffix("\n") { text.removeLast() }
        let created = preview.file.status == .added
        return TranscriptItem(id: id, role: .assistant, kind: .diff, title: (created ? "Created " : "Edited ") + preview.file.path,
                              status: status(call), string: text)
    }
}
#endif
