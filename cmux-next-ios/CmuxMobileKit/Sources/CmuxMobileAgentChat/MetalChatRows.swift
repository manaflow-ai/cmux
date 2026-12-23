// DEBUG and Demo builds only: the Metal transcript prototype (CmuxMetalTranscript) behind `chat.metal`.
#if DEBUG && os(iOS)
import CmuxAgentQuestion
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxMobileDiff
import Foundation

/// The chat's rows (`ChatTranscriptBuilder`, the same rows the UIKit list draws) as the Metal transcript's items,
/// each carrying its UIKit look (`PhoneChatRowID`: style, icon, the row's gap) for `PhoneChatPresenter`.
///
/// One item per row, keyed by the row's id, except an answer: its block rows (one per markdown block in the UIKit
/// list) are one text item holding the whole message, since the Metal document splits markdown into blocks itself
/// and a streamed token then appends to the newest item (`appendText`) instead of replacing a row.
///
/// | Row | Item |
/// | --- | --- |
/// | session line | assistant `thought`, style `session` |
/// | prompt, another agent's message, steer | user `text`, style `prompt` (a bubble); each image attachment a user `image` before it; file names as a last line |
/// | Chief context | user `thought`, style `thought` |
/// | answer blocks | one assistant `text` with the message's markdown, style `answer` |
/// | thought | assistant `thought`, title "Thinking" (live, words shown) or "Thought" (closed) |
/// | tool | assistant `tool`, style `tool`: title `verb\tobject`, its kind's symbol, `status`; no output (the UIKit row is closed) |
/// | tool group | style `group`: title `summary\tduration` |
/// | worked line | style `worked`: its label, the chevron, the hairline |
/// | edit | one assistant `diff` per file, style `edit`: `Edited\tpath\t+N\t−M`, the snippet's lines (12 changed, 1 of context) |
/// | edited files | style `files`: `N files changed\t+N\t−M` |
/// | permission, subagents, working, stopped, failed, notice, who else, background line, subagent pill and footer | style `line`: an icon and one line (failed: the error under it); a permission whose choices left the composer (`c`) taps to bring them back |
/// | a pending question | style `question`: its card's page from the host's `AgentQuestionCardState` (options, Back, Next or Answer, Decline) |
/// | an answered question, next step | assistant `text` (style `answer`) |
/// | action row | style `actions`: copy, share, retry, more |
///
/// Each item's `Target` says what its controls act on (`MetalChatControls`).
enum MetalChatRows {
    /// What made an item, compared before converting again (strings from unchanged turns share storage, so equal
    /// sources compare in constant time).
    enum Source: Equatable {
        case row(ChatRow.Kind, Double)
        /// An answer's markdown, and which of its fences show in full.
        case message(String, Double, Set<Int>)
        case image(String, Int, Double)
        /// A row whose words change with the clock (the working line's elapsed time).
        case timed(ChatRow.Kind, String, Double)
        /// A row drawn open or closed (an edit's Show all, a tool group).
        case fold(ChatRow.Kind, Bool, Double)
        /// A pending question's card, at its state.
        case question(AgentQuestionCardState, Double)
    }

    /// What an item's controls act on.
    enum Target {
        case row(ChatRow)
        /// An answer: its code blocks' rows (UIKit's code cards, in order: their `code-` disclosure keys and code).
        case message(ChatRow, code: [(rowID: String, code: String)])
        /// One file's card of an edit.
        case editFile(ChatRow, fileID: String)
        /// A prompt's attachment (a file chip, an image): every attachment of the message opens, to swipe between.
        case attachment(AgentAttachment, of: [AgentAttachment])

        /// It stands for turns or steps not read yet: what a read brings goes in under it, above the row after it. So it does
        /// not hold the reader's place (`ChatTranscriptList.steadyAnchorRows`).
        var movesUp: Bool {
            guard case .row(let row) = self else { return false }
            if case .sessionStart = row.kind { return true }
            return row.isMissingSteps
        }
    }

    struct Entry {
        var source: Source
        var item: TranscriptItem
    }

    /// The items for `turns` (in order), reusing `memo`'s items whose source did not change. `imageIDs` gets each
    /// image attachment's item id, `targets` what each item's controls act on. `folds`: the chat's disclosures;
    /// `questions`: each pending question's card state (by question id).
    @MainActor
    static func items(_ turns: [ChatTurnRows], messages: [String: String], memo: inout [String: Entry],
                      imageIDs: inout [String: String], targets: inout [String: Target],
                      folds: (String) -> Bool? = { _ in nil },
                      questions: [String: AgentQuestionCardState] = [:]) -> [TranscriptItem] {
        var out: [TranscriptItem] = []
        var seen: Set<String> = []
        targets = [:]
        func emit(_ key: String, _ source: Source, _ target: Target, _ make: () -> TranscriptItem?) {
            guard !seen.contains(key) else { return }
            seen.insert(key)
            let item: TranscriptItem
            if let entry = memo[key], entry.source == source {
                item = entry.item
            } else {
                guard let made = make() else { return }
                memo[key] = Entry(source: source, item: made)
                item = made
            }
            out.append(item)
            targets[item.id] = target
        }
        for turn in turns {
            // Each message's code cards, in order (UIKit's rows; the Metal answer draws them as its fences).
            var codes: [String: [(rowID: String, code: String)]] = [:]
            for row in turn.rows {
                if case .block(let messageID, let block) = row.kind, case .code(_, let code, _) = block.kind {
                    codes[messageID, default: []].append((row.id, code))
                }
            }
            for row in turn.rows {
                switch row.kind {
                case .block(let messageID, _):
                    let markdown = messages[messageID] ?? ""
                    let key = "m-\(messageID)"
                    let cards = codes[messageID] ?? []
                    // "Show all N lines": UIKit's code card's disclosure (`code-` and the card's row id).
                    let open = Set(cards.indices.filter { folds("code-\(cards[$0].rowID)") == true })
                    emit(key, .message(markdown, row.gap, open), .message(row, code: cards)) {
                        TranscriptItem(id: PhoneChatRowID(rowID: key, style: .answer, gap: row.gap).id, role: .assistant,
                                       kind: .text, string: MetalChatLook.cappingFences(markdown, open: open))
                    }
                case .prompt(_, let attachments, _, _), .incoming(_, let attachments, _):
                    var gap = row.gap
                    let frame = MetalChatImages.frame(images: attachments.filter { $0.kind == .image }.count)
                    for attachment in attachments where attachment.kind == .image {
                        let key = "img-\(attachment.id)"
                        let id = PhoneChatRowID(rowID: key, style: .image, gap: gap).id
                        imageIDs[attachment.id] = id
                        emit(key, .image(attachment.id, attachment.data?.count ?? 0, gap), .attachment(attachment, of: attachments)) {
                            TranscriptItem(id: id, role: .user, kind: .image, string: attachment.name, imageSize: frame)
                        }
                        gap = 6
                    }
                    for attachment in attachments where attachment.kind == .file {
                        let key = "file-\(attachment.id)"
                        let size = attachment.data.map { ByteCountFormatter.string(fromByteCount: Int64($0.count), countStyle: .file) } ?? ""
                        emit(key, .row(row.kind, gap), .attachment(attachment, of: attachments)) {
                            TranscriptItem(id: PhoneChatRowID(rowID: key, style: .file, gap: gap).id, role: .user, kind: .tool,
                                           title: "\(attachment.name)\t\(size)", status: .none, string: "")
                        }
                        gap = 6
                    }
                    emit(row.id, .row(row.kind, gap), .row(row)) { item(row, gap: gap) }
                case .edit(let call, let files):
                    if let files, !files.isEmpty {
                        // Show all: every changed line (UIKit's card, opened), for each of the call's files.
                        let open = folds("diff-\(call.id)") == true
                        for (index, preview) in files.enumerated() {
                            let key = "\(row.id)#\(index)"
                            let gap = index == 0 ? row.gap : 8
                            emit(key, .fold(row.kind, open, gap), .editFile(row, fileID: preview.file.id)) {
                                diff(key: key, gap: gap, preview: preview, call: call, open: open)
                            }
                        }
                    } else {
                        emit(row.id, .row(row.kind, row.gap), .row(row)) { item(row, gap: row.gap) }
                    }
                case .working(_, let since):
                    emit(row.id, .timed(row.kind, elapsed(since) ?? "", row.gap), .row(row)) { item(row, gap: row.gap) }
                case .toolGroup(let calls, _):
                    // Open, the group lists its calls under it (UIKit's `ToolGroupView`, opened).
                    let open = folds("group-\(calls.first?.id ?? "")") == true
                    emit(row.id, .fold(row.kind, open, row.gap), .row(row)) { item(row, gap: row.gap, open: open) }
                    if open {
                        for call in calls {
                            let key = "\(row.id)>\(call.id)"
                            emit(key, .row(.tool(call), 0), .row(row)) { tool(key, call) }
                        }
                    }
                case .question(let question) where question.isPending:
                    let state = questions[question.id] ?? AgentQuestionCardState(question: question)
                    emit(row.id, .question(state, row.gap), .row(row)) { questionCard(row, state: state, gap: row.gap) }
                default:
                    emit(row.id, .row(row.kind, row.gap), .row(row)) { item(row, gap: row.gap) }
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

    private static func row(_ row: ChatRow, _ style: PhoneChatRowID.Style, _ title: String, symbol: String? = nil,
                            gap: Double, flags: String = "", status: TranscriptItem.Status = .none,
                            kind: TranscriptItem.Kind = .tool, role: TranscriptItem.Role = .assistant,
                            text: String = "") -> TranscriptItem {
        TranscriptItem(id: PhoneChatRowID(rowID: row.id, style: style, symbol: symbol, gap: gap, flags: flags).id,
                       role: role, kind: kind, title: title, status: status, string: text)
    }

    /// The working line's time, as `WorkingLabel` shows it ("· 12s" from 5 s on).
    static func elapsed(_ since: Date?) -> String? {
        since.flatMap { WorkingLabel.elapsedText(since: $0, at: Date()) }
    }

    private static func line(_ r: ChatRow, _ title: String, _ symbol: String, gap: Double,
                             status: TranscriptItem.Status = .none, text: String = "") -> TranscriptItem {
        row(r, .line, title, symbol: symbol, gap: gap, status: status, text: text)
    }

    private static func toolTitle(_ call: ACPToolCall) -> String {
        let (verb, object) = ToolWording().verb(call)
        guard let object, !object.isEmpty else { return verb }
        return "\(verb)\t\(object)"
    }

    /// A call of an open tool group, under it.
    private static func tool(_ key: String, _ call: ACPToolCall) -> TranscriptItem {
        TranscriptItem(id: PhoneChatRowID(rowID: key, style: .tool, symbol: ToolWording().symbol(call), gap: 0).id,
                       role: .assistant, kind: .tool, title: toolTitle(call), status: status(call), string: "")
    }

    /// A pending question's card at `state`'s page (`PhoneChatPresenter+Question.swift` reads the fields).
    static func questionCard(_ r: ChatRow, state: AgentQuestionCardState, gap: Double) -> TranscriptItem {
        func clean(_ text: String) -> String {
            text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        let question = state.question
        let page = state.item
        let count = question.items.count
        let title = [clean(page.header ?? ""), count > 1 ? "\(state.activeItem + 1) of \(count)" : "", clean(page.prompt),
                     page.multiSelect ? "1" : "0"].joined(separator: "\t")
        var lines = page.options.enumerated().map { index, option in
            ["o", "\(index)", state.isChosen(option, in: page) ? "1" : "0", clean(option.label), clean(option.detail ?? ""),
             page.multiSelect ? "1" : "0"].joined(separator: "\t")
        }
        func flag(_ on: Bool) -> String { on ? "1" : "0" }
        let chose = state.answer.selections[page.id]?.isEmpty == false
        let last = state.activeItem == count - 1
        lines.append(["f", flag(state.activeItem > 0), flag(!last && page.multiSelect), flag(chose),
                      flag(last || state.canSubmit), flag(state.canSubmit),
                      flag(question.source.rejectOption != nil)].joined(separator: "\t"))
        return row(r, .question, title, gap: gap, text: lines.joined(separator: "\n"))
    }

    /// One row's item (answers and edit files go through `items`).
    static func item(_ r: ChatRow, gap: Double, open: Bool = false) -> TranscriptItem? {
        let wording = ToolWording()
        switch r.kind {
        case .sessionStart(let date, let earlier):
            return row(r, .session, "", gap: gap, kind: .thought, text: ChatRow.sessionLine(date, earlier: earlier))
        case .prompt(let text, _, _, _):
            // Its images and files are their own items, above it (`items`).
            return row(r, .prompt, "", gap: gap, kind: .text, role: .user, text: text)
        case .chiefContext(let text, _):
            return row(r, .thought, "Context", symbol: "text.bubble", gap: gap, kind: .thought, role: .user, text: text)
        case .incoming(let incoming, _, _):
            let body = incoming.messages.map { "\($0.sender)\n\n\($0.text)" }.joined(separator: "\n\n")
            return row(r, .prompt, "", gap: gap, kind: .text, role: .user, text: body)
        case .steer(let message):
            let body = message.incoming.map { $0.messages.map { "\($0.sender)\n\n\($0.text)" }.joined(separator: "\n\n") } ?? message.text
            return row(r, .prompt, "", gap: gap, kind: .text, role: .user, text: body)
        case .block:
            return nil
        case .actions(let turn, let isLast):
            let duration = wording.shown(turn.duration).map { wording.duration($0) } ?? ""
            return row(r, .actions, duration, gap: gap, flags: isLast ? "r" : "")
        case .thought(let text, let isLive):
            return row(r, .thought, isLive ? "Thinking" : "Thought", symbol: "brain", gap: gap,
                       status: isLive ? .running : .none, kind: .thought, text: text)
        case .worked(let line):
            let chevron = line.empty ? "" : (line.open ? "chevron.down" : "chevron.right")
            let hairline = !line.empty && (line.open || !line.alone)
            return row(r, .worked, line.label, symbol: chevron.isEmpty ? nil : chevron, gap: gap, flags: hairline ? "h" : "")
        case .missingSteps:
            // Drawn, it asks for them (`MetalChatTranscript.readMissingSteps`).
            return row(r, .line, MissingStepsRow.words, symbol: "circle.dotted", gap: gap, flags: "f")
        case .tool(let call), .edit(let call, _):
            return row(r, .tool, toolTitle(call), symbol: wording.symbol(call), gap: gap, status: status(call))
        case .toolGroup(let calls, let running):
            let anyRunning = running && calls.contains(where: \.isRunning)
            let failed = calls.contains { $0.status == .failed }
            var title = MacToolRun.label(calls)
            if let start = calls.compactMap(\.startedAt).min(), let end = calls.compactMap(\.endedAt).max(),
               let seconds = wording.shown(end.timeIntervalSince(start)) {
                title += "\t" + wording.duration(seconds)
            }
            return row(r, .group, title, symbol: "square.stack.3d.down.right", gap: gap, flags: open ? "o" : "",
                       status: anyRunning ? .running : (failed ? .failed : .completed))
        case .permission(let record, let offersChoices):
            let waiting = record.resolution == nil
            return row(r, .line, "Allow \(record.request.toolCall.title)?", symbol: "hand.raised", gap: gap,
                       flags: offersChoices && waiting ? "c" : "", status: waiting ? .running : .none)
        case .question(let question):
            return row(r, .answer, "", gap: gap, kind: .text, text: question.items.map(\.prompt).joined(separator: "\n\n"))
        case .subagents(let ids):
            return line(r, ids.count == 1 ? "Started a subagent" : "Started \(ids.count) subagents", "person.2", gap: gap)
        case .working(let label, let since):
            return row(r, .working, "\(label)\t\(elapsed(since) ?? "")", gap: gap, status: .running)
        case .editedFiles(let changes):
            let count = changes.files.count
            let files = changes.files.enumerated().map { index, file in
                [file.status == .added ? "a" : "m", file.fileName, file.directory, "+\(file.additions)", "\u{2212}\(file.deletions)", "\(index)"]
                    .joined(separator: "\t")
            }
            return row(r, .files, "\(count) file\(count == 1 ? "" : "s") changed\t+\(changes.additions)\t\u{2212}\(changes.deletions)",
                       gap: gap, text: files.joined(separator: "\n"))
        case .stopped:
            return line(r, "Stopped", "stop.circle", gap: gap)
        case .failed(_, let error):
            return line(r, "Something went wrong", "exclamationmark.triangle.fill", gap: gap, status: .failed, text: error ?? "")
        case .nextStep(let ask, let answer, _):
            let text = [ask.question, answer.map { "\u{2192} \($0)" }].compactMap { $0 }.joined(separator: "\n\n")
            return row(r, .answer, "", gap: gap, kind: .text, text: text)
        case .whoElse(_, let call):
            let sessions = call.answer?.sessions.count ?? 0
            let words = call.pending ? "Checking who else is working here"
                : (sessions == 0 ? "No other session is working here" : "\(sessions) other session\(sessions == 1 ? "" : "s") working here")
            return line(r, words, "person.2.wave.2", gap: gap, status: call.pending ? .running : .none)
        case .notice(let notice):
            return line(r, notice.text, "info.circle", gap: gap)
        case .backgroundLine(let background):
            return line(r, "Background task finished: \(background.end.task)", "clock.arrow.circlepath", gap: gap,
                        status: background.running ? .running : (background.end.failed ? .failed : .none))
        case .subagentOf(let parent):
            return line(r, "Subagent of \(parent)", "arrow.turn.up.left", gap: gap)
        case .subagentFooter(let footer):
            return line(r, footer.action ?? "Subagent", "person.crop.circle", gap: gap)
        }
    }

    /// An edited file's card: its snippet as `+`, `-`, space lines (the lines the UIKit card shows), and a last
    /// `@@ N more lines` line when it shows only part.
    static func diff(key: String, gap: Double, preview: ChatDiffCache.EditPreview, call: ACPToolCall,
                     open: Bool = false) -> TranscriptItem {
        var text = ""
        let shown = open ? preview.long : preview.short
        for line in shown.lines {
            switch line.kind {
            case .added: text += "+"
            case .removed: text += "-"
            case .context: text += " "
            }
            text += line.text
            text += "\n"
        }
        if shown.remaining > 0 { text += "@@ \(shown.remaining) more lines\n" }
        if text.hasSuffix("\n") { text.removeLast() }
        let file = preview.file
        let title = [file.status == .added ? "Created" : "Edited", file.path,
                     file.additions > 0 ? "+\(file.additions)" : "", file.deletions > 0 ? "\u{2212}\(file.deletions)" : ""]
            .joined(separator: "\t")
        return TranscriptItem(id: PhoneChatRowID(rowID: key, style: .edit, gap: gap).id, role: .assistant, kind: .diff,
                              title: title, status: status(call), string: text)
    }
}
#endif
