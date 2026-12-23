import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// A page row (``AgentPaneMetalPageRow``) as the item the Metal transcript draws: the same drawings the records path uses
/// (``MacAgentPaneMarks``), with the page's words in them. One row is one item, so a place in the page's list is a place in
/// the view's.
///
/// | row | item |
/// | --- | --- |
/// | `prompt`, `text`, `body` | `.text`: the bubble (its `date` over it), a reply's Markdown, an opened message's words |
/// | `line`, `head`, `live`, `note`, `face` | `.tool` titled ``MacAgentPanePageRow``; an opened line's text is its output |
/// | `field`, `result` | `.tool` titled ``MacAgentPanePageRow``: one argument of an opened call, what it returned |
/// | `found` | `.tool` titled ``MacAgentPanePageRow``, a leaf for each file and line; a read's lines a `.diff` that changes none |
/// | `diff`, `edit` | `.diff`: one file's patch in a card, an edited-files card's head |
/// | `error`, `received`, `footer`, `end` | `.tool` titled as a card, as is the `note` under an opened message (`details`) and the one over a prompt of the Chief's (`context`) |
nonisolated struct AgentPaneMetalPageItem {
    /// What a row's room depends on: the row over it.
    enum Above: Equatable {
        case none, prompt, text(fenced: Bool), head(open: Bool), trailing, file, error
        /// `shows`: it is open, with its call's pictures under it.
        case line(shows: Bool)
        /// A part of what a call opened: `raw`, of the call as it came.
        case detail(raw: Bool)
        /// It stands in the gap between its neighbours, whose upper one is this far over its end.
        case within(Double)
        /// `stays`: a failed turn's, whose buttons show at rest.
        case footer(stays: Bool)
        /// An edited-files card: its head, or one of its files.
        case card(file: Bool)
        /// The line under an opened message (Details, Raw), whose drawing runs this far past React's box.
        case details(Double)

        init(_ row: AgentPaneMetalPageRow?) {
            guard let row else { self = .none; return }
            switch row.k {
            case .prompt: self = .prompt
            // Drawn from the page's own blocks, a reply ends where its last one does.
            case .text where row.md != nil: self = .text(fenced: false)
            case .text:
                let end = row.text?.reversed().prefix { $0 == "`" || $0 == "~" || $0.isWhitespace }.filter { !$0.isWhitespace } ?? []
                self = .text(fenced: end.count >= 3)
            case .head: self = .head(open: row.open == true)
            // A line under a bubble is 16 tall, a date 20, any other words 32.
            case .note where row.quiet == true: self = .within((row.above ?? 0) + (row.trailing == true || row.isSince ? 16 : row.date == nil ? 32 : 20))
            case .note where row.trailing == true: self = .trailing
            // Its card has 7 under it; the line alone, 6, or 2 over the rows it opened.
            case .note where row.look == "details": self = .details(row.open != true ? 6 : row.text?.isEmpty == false ? 7 : 2)
            case .note where row.look != nil: self = .detail(raw: false)
            case .line, .live, .received, .body, .note, .face: self = .line(shows: row.open == true && row.pictures?.isEmpty == false)
            case .diff: self = row.joins == true ? .card(file: true) : .file
            case .edit: self = .card(file: false)
            case .field, .result, .found: self = .detail(raw: row.part == "raw")
            case .footer: self = .footer(stays: row.alone == true)
            case .error: self = .error
            case .end: self = .none
            }
        }
    }

    let row: AgentPaneMetalPageRow
    /// The row over it that draws something.
    let above: Above
    /// A footer with nothing in it is between the two, which takes no line (conversation.css `.cv-turn-actions--empty`).
    var past = false
    /// The page's own card stands between the two (``AgentPaneMetalPageRow/isUnderCall``).
    var onCard = false
    /// Its code cards the reader wraps, by where their fences open, or by their leaves (``PageReply``). Kept on this side: the
    /// page's own row is not drawn.
    let wrapped: Set<Int>
    /// The reader pressed its Show all: a `found`'s or an output's, which is the app's own too.
    var unfolded = false
    /// The reader has its output shown as it came, not as the Markdown it is.
    var asCame = false
    /// What its buttons stand over, and how far before a bubble's edge words in its buttons' line end.
    var below = AgentPaneMetalPageBelow(), edge: Double?

    var item: TranscriptItem {
        var item = made
        if row.k != .edit { item.tip = row.tip ?? "" } // an edit's is on its card (``edits``)
        item.indent = row.indent ?? 0
        item.face = face
        return item
    }

    /// The row as the page laid it out, each press by the name this side has for it: a disclosure keeps its row in place, a menu opens
    /// where its button is (``AgentPaneMetalPageRows/run(_:item:pane:)``).
    private var face: RowFace? {
        guard var face = row.face else { return nil }
        for index in (face.spots ?? []).indices {
            guard let press = face.spots?[index].press else { continue }
            let named = press == row.toggle ? "toggle" : face.spots?[index].menu == true ? "menu:" + press : row.buttons?.contains { $0.id == press } == true ? press : "press:" + press
            face.spots?[index].press = named
        }
        return face
    }

    private var made: TranscriptItem {
        switch row.k {
        case .prompt:
            return text(role: .user, title: row.date.map { MacAgentPaneMarks.date + $0 } ?? "")
        case .text: return text(role: .assistant, title: MacAgentPaneMarks.wrapTitle("", cards: Array(wrapped)))
        case .body: return text(role: .assistant, title: MacAgentPaneMarks.wrapTitle(MacAgentPaneMarks.message, cards: Array(wrapped)))
        case .note where row.look == "details":
            return tool(card(["received-details", row.label ?? ""]), text: row.open == true ? row.text ?? "" : "")
        case .note where row.look == "context":
            return tool(card(["context", row.label ?? "", row.buttons?.first?.label ?? "", row.date ?? ""]), text: row.open == true ? row.text ?? "" : "")
        case .note where row.look == "aside": return tool(card(["aside", row.label ?? "", row.state == "failed" ? "1" : ""]))
        case .note where row.editing != nil: return text(role: .assistant, title: "")
        case .line, .head, .live, .note, .face: return words
        case .field, .result: return detail
        case .found: return found
        case .diff: return file
        case .edit: return edits
        case .error:
            return tool(card(["error", row.label ?? "", actions, row.text ?? "", row.above == nil && Self.isWork(above) ? "row" : "", row.toggle == nil ? "plain" : "", row.word ?? ""]))
        case .received:
            let reply = row.buttons?.first { $0.icon == nil }
            return tool(card(["received", row.label ?? "", row.word ?? "", String(row.tone ?? 0), row.at.map { String($0) } ?? "", row.sender ?? "", reply?.label ?? "", reply?.id ?? ""]))
        case .footer where row.takesNoLine && !row.offersBelow:
            return TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.hidden, text: [])
        case .footer:
            let fields = [row.quiet != true && (row.shown == true || row.alone == true) ? "footer" : "footer-rest", footerRoom] + (row.word.map { ["say:" + $0] } ?? [])
            var item = tool(card(fields))
            item.offer = row.offer(over: below)
            return item
        case .end: return tool(card(["end"]))
        }
    }

    private func text(role: TranscriptItem.Role, title: String) -> TranscriptItem {
        let title = roomed(title)
        if let editing = row.editing {
            var item = TranscriptItem(id: row.id, role: role, kind: .text, title: title, string: "")
            item.imageSize = CGSize(width: 1, height: editing.h)
            return item
        }
        if let rich = row.rich {
            var item = TranscriptItem(id: row.id, role: role, kind: .text, title: title, rich: rich)
            item.fold = row.fold.map { RichFold(more: $0.more, less: $0.less, open: row.open == true, cut: $0.head == true && row.open != true, lines: $0.rows) }
            item.offer = row.offer(over: below)
            return item
        }
        var item = TranscriptItem(id: row.id, role: role, kind: .text, title: title, string: row.text ?? "")
        item.offer = row.offer(over: below)
        return item
    }

    private func tool(_ title: String, status: TranscriptItem.Status = .completed, text: String = "") -> TranscriptItem {
        TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: roomed(title) + openMark, status: status, string: text)
    }

    private var openMark: String { row.open == true ? MacAgentPaneMarks.open : "" }

    private func card(_ fields: [String]) -> String {
        MacAgentPaneMarks.card + fields.map { Self.plain($0) }.joined(separator: MacAgentPaneMarks.field)
    }

    /// Words with none of the title's own marks in them.
    static func plain(_ words: String) -> String {
        guard words.unicodeScalars.contains(where: { (0x14...0x1F).contains($0.value) }) else { return words }
        return String(String.UnicodeScalarView(words.unicodeScalars.map { (0x14...0x1F).contains($0.value) ? " " : $0 }))
    }

    // MARK: One-line rows

    private var words: TranscriptItem {
        let kinds: [AgentPaneMetalPageRow.Kind: MacAgentPanePageRow.Kind] = [.line: .line, .head: .head, .live: .live]
        var page = MacAgentPanePageRow(kind: kinds[row.k] ?? (row.date == nil ? .note : .date))
        page.label = row.date ?? row.label ?? ""
        page.icon = row.icon ?? (row.k == .note ? "" : "tool.group")
        (page.names, page.raw) = (row.k == .note && row.look == "name", row.k == .note && row.look == "raw")
        page.word = row.isSince ? "" : row.word ?? ""
        page.news = row.since.map { .init(label: $0.label, word: $0.word) }
        page.counts = row.counts ?? []
        page.clock = row.clock.map { .init(before: $0.before, after: $0.after, base: $0.base, from: $0.from ?? 0) }
        page.marks = row.marks?.drawn ?? .init()
        page.command = row.cmd
        (page.folder, page.took, page.exit) = (row.folder ?? "", row.took ?? "", row.exit ?? "")
        page.toggles = row.toggle != nil
        page.alone = row.alone == true
        page.thought = row.icon == "tool.thought"
        (page.trailing, page.past) = (row.trailing == true, edge)
        page.follows = row.follows == true
        page.step = row.run?.isEmpty == false
        (page.heading, page.gap) = (row.heading == true, row.gap == true)
        let output = row.open == true ? self.output : (text: "", md: nil, fold: nil)
        answer(&page, output.md != nil)
        let status: TranscriptItem.Status = row.state == "running" ? .running : row.word == nil || row.k == .head || row.isSince ? .completed : .failed
        var item = tool(page.title, status: status, text: output.text)
        item.pictures = (row.pictures ?? []).map { RichPicture($0) }
        if let md = output.md { (item.text, item.leaves) = (md.text, md.leaves) }
        item.fold = output.fold
        if let command = row.cmd, let ink = row.cmdInk {
            let bytes = Array(command.utf8)
            item.ink = CodeInk([ink.count / 2] + ink, lines: [0..<bytes.count], of: bytes)
        }
        if let find = row.find, find.count == 2, find[0] >= 0, find[0] < find[1] { item.searched = find[0]..<find[1] }
        item.facts = (row.facts ?? []).map { $0.at.count == 2 && $0.at[0] >= 0 && $0.at[0] <= $0.at[1] ? $0.at[0]..<$0.at[1] : 0..<0 }
        return item
    }

    /// What shows of the row's output: of a long one its end, until the reader asks for all of it, and its Markdown until they ask for
    /// it as it came.
    private var output: (text: String, md: RichText?, fold: RichFold?) {
        let text = row.text ?? "", open = row.fold?.press == nil ? unfolded : row.fold?.open == true
        let foot = row.fold.map { RichFold(more: $0.more, less: $0.less, open: open, cut: true) }
        if !asCame, row.raw != nil, let md = row.md { return ("", md.rich, row.fold?.press == nil ? nil : foot) }
        guard let most = row.fold?.tail, most.count == 2, let tail = Self.tail(text, lines: most[0], units: most[1]) else { return (text, nil, nil) }
        return (open ? text : "\u{2026}\n" + tail, nil, foot)
    }

    /// What the title of a row with an output says of it. Its Markdown has no Wrap lines but its code cards'.
    private func answer(_ page: inout MacAgentPanePageRow, _ reads: Bool) {
        page.wraps = reads ? nil : row.wrap
        if row.isOpened { (page.source, page.asCame) = (row.raw ?? "", asCame) }
        page.wrapped = wrapped
    }

    /// The last `lines` lines of `text`, and no more than `units` characters of them as the page counts them (toolOutputModel.ts
    /// `outputTail`); nil: it has no more. A line break at its end begins no line.
    static func tail(_ text: String, lines: Int, units: Int) -> Substring? {
        let bytes = text.utf8, breaks = UInt8(ascii: "\n")
        var at = bytes.last == breaks ? bytes.index(before: bytes.endIndex) : bytes.endIndex, left = lines
        while left > 0, let line = bytes[..<at].lastIndex(of: breaks) { (at, left) = (line, left - 1) }
        var start = left > 0 ? text.startIndex : bytes.index(after: at)
        if let far = text.utf16.index(text.endIndex, offsetBy: -units, limitedBy: text.startIndex), far > start {
            // Never from inside a character.
            start = far.samePosition(in: text.unicodeScalars) ?? text.utf16.index(after: far)
        }
        return start > text.startIndex ? text[start...] : nil
    }

    /// One argument of an opened call, or what the call returned: always open, it has no line of its own to press.
    private var detail: TranscriptItem {
        var page = MacAgentPanePageRow(kind: row.k == .field ? .field : .result)
        (page.head, page.label) = (row.head ?? "", row.label ?? "")
        page.word = row.buttons?.first?.label ?? ""
        (page.joins, page.more, page.prose) = (row.joins == true, row.more == true, row.look == "prose")
        if row.part != nil { page.part = part }
        let value = row.k == .field ? row.md.map { PageReply($0.blocks, field: true).rich } : nil
        let output = value == nil ? self.output : (text: "", md: value, fold: nil)
        answer(&page, output.md != nil)
        let title = roomed(page.title) + MacAgentPaneMarks.open
        var item = TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: title, status: .completed, string: output.text)
        if let md = output.md { (item.text, item.leaves) = (md.text, md.leaves) }
        item.fold = output.fold
        item.ink = row.textInk.flatMap { CodeInk($0, lines: Self.lines(of: item.text), of: item.text) }
        // Find reads a call once, as its parts have it.
        if row.part == "raw" { item.searched = 0..<0 }
        return item
    }

    /// How a part of a call is drawn under its heading.
    private var part: MacAgentPanePageRow.Part {
        switch row.look {
        case "json": .asked
        case "code": .code
        case "lines": .lines
        default: .output
        }
    }

    /// Where the lines of `text` are.
    static func lines(of text: [UInt8]) -> [Range<Int>] {
        text.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map(\.indices)
    }

    // MARK: What was found

    /// What a search found: its counts, then each file with its lines. What a read found is a file's card.
    private var found: TranscriptItem {
        if case .peek(let peek)? = row.md?.blocks.first { return self.peek(peek) }
        var page = MacAgentPanePageRow(kind: .found)
        page.label = row.label ?? ""
        let title = roomed(page.title) + MacAgentPaneMarks.open
        var item = TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: title, rich: row.md?.rich ?? RichText())
        item.fold = row.fold.map { RichFold(more: $0.more, less: $0.less, open: unfolded, cut: true, rows: $0.rows) }
        return item
    }

    /// A read's lines as a patch that changes none of them, numbered from where the read began, and the last one's number.
    static func patch(of peek: PagePeek) -> (text: String, last: Int) {
        let lines = peek.code.split(separator: "\n", omittingEmptySubsequences: false)
        return ("@@ -\(peek.from),\(lines.count) +\(peek.from),\(lines.count) @@\n" + lines.map { " " + $0 }.joined(separator: "\n"), peek.from + lines.count - 1)
    }

    private func peek(_ peek: PagePeek) -> TranscriptItem {
        let (patch, last) = Self.patch(of: peek)
        let fields = [peek.t, peek.range, "", peek.opens == true ? "snro" : "snr", MacAgentPanePresenter.numbers(digits: String(last).count, bare: []), peek.path, "-", peek.icon]
        let title = roomed(MacAgentPaneMarks.file + fields.map(Self.plain).joined(separator: MacAgentPaneMarks.field))
        return TranscriptItem(id: row.id, role: .assistant, kind: .diff, title: title + MacAgentPaneMarks.open, string: patch)
    }

    // MARK: Edits

    /// An edit card's or a file's title: its words, counts, flags, line numbers, path, the words on its Undo, those for
    /// an edit that changes no line, and those a closed card's counts give way to.
    private func edit(_ mark: String, flags: String, numbers: String = "", path: String = "", undo: String = "-") -> String {
        let counts = row.counts ?? [], words = [row.label, row.word].compactMap(\.self).joined(separator: " \u{B7} ")
        let fields = [words, counts.first ?? "", counts.count > 1 ? counts[1] : "", flags, numbers, path, undo, row.none ?? "", row.view ?? ""].map(Self.plain)
        return roomed(mark + fields.joined(separator: MacAgentPaneMarks.field)) + openMark
    }

    private var edits: TranscriptItem {
        let title = edit(MacAgentPaneMarks.edit, flags: row.more == true ? "j" : "", path: row.tip ?? "", undo: undo?.label ?? "-")
        return TranscriptItem(id: row.id, role: .assistant, kind: .diff, title: title, status: .completed, text: [])
    }

    private var file: TranscriptItem {
        let flags = [(row.open != true, "f"), (row.wrap == true, "w"), (row.wrap == nil, "n"), (row.joins == true, "c"), (row.joins == true && above == .card(file: true), "l"), (row.more == true, "j"), (row.toggle == nil, "s"),
                     (row.inset == true, "i")]
        let patch = Self.patch(row.text ?? "")
        // The widest number any of its numbered edits shows.
        var most = 0
        let bare = Set(row.bare ?? [])
        patch.withUnsafeBufferPointer { text in
            PatchLine.read(text) { _, line in
                if line.kind == .code, !bare.contains(line.edit) { most = max(most, line.number) }
                return true
            }
        }
        let numbers = most == 0 ? "" : MacAgentPanePresenter.numbers(digits: String(most).count, bare: bare.sorted())
        let title = edit(MacAgentPaneMarks.file, flags: flags.filter(\.0).map(\.1).joined(), numbers: numbers,
                         path: MacAgentPanePresenter.diffPath(patch))
        return TranscriptItem(id: row.id, role: .assistant, kind: .diff, title: title, status: .completed, text: patch)
    }

    /// A patch as its item has it.
    static func patch(_ words: String) -> [UInt8] {
        var patch = Array(words.utf8)
        if patch.last == UInt8(ascii: "\n") { patch.removeLast() }
        return patch
    }

    private var undo: AgentPaneMetalPageRow.Button? { row.buttons?.first { $0.icon == "action.undo" } }

    // MARK: Cards

    /// An error card's buttons but its ×, which the card draws itself.
    private var actions: String {
        (row.buttons ?? []).filter { $0.icon != "action.close" }
            .map { [$0.id, Self.unmarked($0.label), $0.primary == true ? "1" : "0"].joined(separator: "=") }.joined(separator: "\t")
    }

    private static func unmarked(_ label: String) -> String {
        label.replacingOccurrences(of: "=", with: " ").replacingOccurrences(of: "\t", with: " ")
    }
}
#endif
