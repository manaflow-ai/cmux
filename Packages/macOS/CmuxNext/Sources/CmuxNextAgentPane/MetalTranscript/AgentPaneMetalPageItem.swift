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
/// | `line`, `head`, `live`, `note` | `.tool` titled ``MacAgentPanePageRow``; an opened line's text is its output |
/// | `field`, `result` | `.tool` titled ``MacAgentPanePageRow``: one argument of an opened call, what it returned |
/// | `found` | `.tool` titled ``MacAgentPanePageRow``, a leaf for each file and line; a read's lines a `.diff` that changes none |
/// | `diff`, `edit` | `.diff`: one file's patch in a card, an edited-files card's head |
/// | `error`, `received`, `footer`, `end` | `.tool` titled as a card |
nonisolated struct AgentPaneMetalPageItem {
    /// What a row's room depends on: the row over it.
    enum Above: Equatable {
        case none, prompt, text(fenced: Bool), head(open: Bool), line, trailing, file, detail, error
        /// It stands in the gap between its neighbours, whose upper one is this far over its end.
        case within(Double)
        /// `stays`: a failed turn's, whose buttons show at rest.
        case footer(stays: Bool)
        /// An edited-files card: its head, or one of its files.
        case card(file: Bool)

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
            case .note where row.look != nil: self = .detail
            case .line, .live, .received, .body, .note: self = .line
            case .diff: self = row.joins == true ? .card(file: true) : .file
            case .edit: self = .card(file: false)
            case .field, .result, .found: self = .detail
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
        return item
    }

    private var made: TranscriptItem {
        switch row.k {
        case .prompt:
            return text(role: .user, title: row.date.map { MacAgentPaneMarks.date + $0 } ?? "")
        case .text: return text(role: .assistant, title: MacAgentPaneMarks.wrapTitle("", cards: Array(wrapped)))
        case .body: return text(role: .assistant, title: MacAgentPaneMarks.wrapTitle(MacAgentPaneMarks.message, cards: Array(wrapped)))
        case .line, .head, .live, .note: return words
        case .field, .result: return detail
        case .found: return found
        case .diff: return file
        case .edit: return edits
        case .error:
            return tool(card(["error", row.label ?? "", actions, row.text ?? "", row.above == nil && Self.isWork(above) ? "row" : "", row.toggle == nil ? "plain" : "", row.word ?? ""]))
        case .received:
            return tool(card(["received", row.label ?? "", row.word ?? "", String(row.tone ?? 0), row.at.map { String($0) } ?? ""]))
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
            item.fold = row.fold.map { RichFold(more: $0.more, less: $0.less, open: row.open == true, cut: $0.head == true && row.open != true) }
            item.offer = row.offer(over: below)
            return item
        }
        var item = TranscriptItem(id: row.id, role: role, kind: .text, title: title, string: row.text ?? "")
        item.offer = row.offer(over: below)
        return item
    }

    private func tool(_ title: String, status: TranscriptItem.Status = .completed, text: String = "", image: CGSize = .zero) -> TranscriptItem {
        TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: roomed(title) + openMark, status: status,
                       string: text, imageSize: image)
    }

    private var openMark: String { row.open == true ? MacAgentPaneMarks.open : "" }

    private func card(_ fields: [String]) -> String {
        MacAgentPaneMarks.card + fields.map { Self.plain($0) }.joined(separator: MacAgentPaneMarks.field)
    }

    /// Words with none of the title's own marks in them.
    private static func plain(_ words: String) -> String {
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
        var item = tool(page.title, status: status, text: output.text, image: row.imageData.map(AgentPaneMetalRecords.imageSize) ?? .zero)
        if let md = output.md { (item.text, item.leaves) = (md.text, md.leaves) }
        item.fold = output.fold
        if let command = row.cmd, let ink = row.cmdInk {
            let bytes = Array(command.utf8)
            item.ink = CodeInk([ink.count / 2] + ink, lines: [0..<bytes.count], of: bytes)
        }
        if let find = row.find, find.count == 2, find[0] >= 0, find[0] < find[1] { item.searched = find[0]..<find[1] }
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
        let value = row.k == .field ? row.md.map { PageReply($0.blocks, field: true).rich } : nil
        let output = value == nil ? self.output : (text: "", md: value, fold: nil)
        answer(&page, output.md != nil)
        let title = roomed(page.title) + MacAgentPaneMarks.open
        var item = TranscriptItem(id: row.id, role: .assistant, kind: .tool, title: title, status: .completed, string: output.text)
        if let md = output.md { (item.text, item.leaves) = (md.text, md.leaves) }
        item.fold = output.fold
        return item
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

    // MARK: Room

    private static func isWork(_ above: Above) -> Bool { above == .line || above == .file || above == .detail || above == .head(open: true) }

    /// What a footer stands under, for its room (`MacAgentPaneCards` `footer`).
    private var footerRoom: String {
        guard row.above == nil, row.quiet != true else { return "" }
        return switch above {
        case .text(let fenced): fenced ? "" : "pad"
        case .head(open: false), .prompt: "fold"
        case .card: "card"
        case .error, .footer, .none: ""
        case .head, .line, .trailing, .within, .file, .detail: "pad"
        }
    }

    /// `title` with the row's room: the page's own gap over it, as this row's block and the one over it stand in React's boxes. From
    /// an older build, which sent none, what the presenter's gap falls short of it.
    private func roomed(_ title: String) -> String {
        let runs = (row.run ?? []).map(Self.plain)
        if row.k == .footer, row.quiet == true { return MacAgentPaneMarks.roomed(title, 0, whole: true, runs: runs) }
        guard let gap = row.above else { return MacAgentPaneMarks.roomed(title, between + (past ? passed : 0), runs: runs) }
        return MacAgentPaneMarks.roomed(title, gap + under + inside, whole: true, runs: runs)
    }

    /// What of React's box the block over this one leaves under it.
    private var under: Double {
        switch above {
        // A turn's closed line draws 24 of its 40. The card of one that failed is 3 lower there (measured).
        case .head(open: false): row.k == .error ? 19 : 16
        case .within(let over): -over
        // The error card's block ends 11 under the card.
        case .error: -11
        default: 0
        }
    }

    /// Where this row's block begins in React's box.
    private var inside: Double {
        switch row.k {
        case .head: 4
        // Its buttons' middle, 5 under the block's top, is in the middle of a 32 px row.
        case .footer: 11
        // The card is 19 under its block's top.
        case .error: -19
        // The presenter's room under the chat has the 24 a turn's footer keeps in it.
        case .end: -24
        default: 0
        }
    }

    /// Points more over the row than the presenter's own gap (``MacAgentPanePresenter/gapAbove``), which goes by the kinds of the
    /// two items and takes an empty footer between them for a line: `between`, and `passed` past such a footer.

    /// What the presenter's gap under a line falls short of the one under what is over the empty footer.
    private var passed: Double {
        switch (above, row.k) {
        case (.prompt, .head): 36
        case (.prompt, .line), (.prompt, .live), (.prompt, .note), (.prompt, .diff): 32
        case (.prompt, .text), (.prompt, .edit), (.text, .line), (.text, .head), (.text, .live), (.text, .note), (.text, .diff): 16
        case (.text, .text): 8
        default: 0
        }
    }

    /// The pairs React spaces by what they are (transcriptGrid.ts `transcriptGap`), which their kinds do not say. A turn's line is
    /// in a 40 px row (its rule at the end of it), of which its drawing takes 20 from the 4th on while it is closed, and all but
    /// those 4 while it is open.
    private var between: Double {
        switch (row.k, above) {
        // A turn that began by itself, right under the one before: its turn's room.
        case (.text, .footer): 16
        // One that failed under one whose buttons stay.
        case (.head, .footer(stays: true)): 4
        case (.head, .footer), (.head, .line), (.head, .file), (.head, .detail), (.head, .card), (.head, .error), (.head, .head(open: false)): 20
        case (.head, .head(open: true)): 4
        case (.head, .text): 12
        case (.prompt, .head(open: false)): 16
        // The status under a bubble (waiting to be read, how it was sent) belongs to it: 9 under it, the live line 13 under.
        case (.note, .prompt) where row.trailing == true: -15
        case (.live, .trailing): -3
        case (_, .trailing): 13
        // Under a turn's closed line the first row of its work clears the line's rule.
        case (.line, .head(open: false)), (.live, .head(open: false)), (.note, .head(open: false)): 16
        // Another agent's message there begins the next turn.
        case (.received, .head(open: false)): 32
        case (.line, .footer), (.received, .footer), (.live, .footer): 16
        case (.received, .prompt): 32
        case (.received, .text), (.received, .card), (.line, .card), (.note, .card): 16
        // The live line stands 8 under any row, a block under a bubble.
        case (.live, .text), (.live, .prompt): -8
        case (.live, .line), (.live, .file), (.live, .detail), (.live, .card): 8
        // An opened call's cards stand 2 under its line, and 8 apart, which the one over keeps.
        case (.field, .line), (.result, .line), (.found, .line): 2
        // So do the call's machine name over them, and its Raw under them.
        case (.note, .line) where row.look != nil, (.note, .detail) where row.look != nil: 2
        default: 0
        }
    }
}
#endif
