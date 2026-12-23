import CmuxMetalTranscriptCore

/// What the Mac mapping (the app's `AgentPaneMetalRecords`) tells the presenter through an item's title, since a
/// header block is laid out from its item alone:
///
/// - a title ending in `open` is a row the reader opened (its output, diff or folded work shows);
/// - `hidden` is a row inside a closed fold: it lays out empty and keeps its place, so opening the fold is a replace
///   of each row;
/// - a title starting with `card` is one of the pane's cards (an error card, a turn's action row): its fields follow,
///   `field`-separated;
/// - a fold row whose title ends in `field` stands alone (its turn has no reply): closed, it draws no rule;
/// - a prompt's title starting with `date` is the timestamp line over it ("Yesterday 5:04 PM");
/// - a reply's title starting with `message` is an opened message's words: its Markdown in a card with a corner Copy
///   (``MacAgentPanePresenter/messageBody``);
/// - a shell call's title is "Run", the command in backticks, `field`, then the row's words ("Ran tests with cargo"),
///   then `field` and its flags (``shellTitle(_:flipped:table:)``);
/// - a title starting with `page` is a row the page itself drew (``MacAgentPanePageRow``); `edit` starts an edited-files
///   card whatever its words, and `file` one file of an opened edit or card, both with the edit card's fields;
/// - `room`, a number and `room` before any of these is more room over the row (points); names after the number, `field`
///   before each, are the opened runs whose scroll boxes the row is in (``runs(_:)``).
///
/// Icons are the cmux icon pack's, as the pane draws them (`conversation/icons.tsx`), not SF Symbols: the host
/// registers each pack drawing under `icon(name)` (``packIcons``).
public enum MacAgentPaneMarks {
    public static var open: String { "\u{1D}" }
    public static var hidden: String { "\u{1E}" }
    public static var card: String { "\u{1C}" }
    public static var field: String { "\u{1F}" }
    /// A message's title ends in `wrapped` and the code cards the reader wraps (their Wrap lines), each by its fence's
    /// place in the message: `wrapTitle(_:cards:)`.
    public static var wrapped: String { "\u{1A}" }
    /// A prompt whose title starts with `date` has a timestamp line over it (the rest of the title).
    public static var date: String { "\u{1B}" }
    /// A text item that is an opened message's words (another agent's), drawn in its card.
    public static var message: String { "\u{19}" }
    /// A fold whose title starts with `unprompted` opens a turn another agent's message started: no bubble over it,
    /// so it keeps a turn's room under the turn before.
    public static var unprompted: String { "\u{18}" }
    public static var page: String { "\u{17}" }
    public static var edit: String { "\u{16}" }
    public static var file: String { "\u{15}" }
    public static var room: String { "\u{14}" }

    /// The pack icons the presenter draws.
    public static var packIcons: [String] {
        ["code", "action.copy", "text.wrap", "disclosure.collapsed", "disclosure.expanded", "disclosure.folded",
         "action.edit", "tool.shell", "tool.read", "tool.group", "diff.file", "action.undo", "action.retry",
         "agent.fork", "action.close", "status.failure", "media.audio", "action.more", "time.waiting", "link.external",
         "task.ai", "view.expand", "site.permission.images"]
    }

    /// The atlas name of pack icon `name`.
    public static func icon(_ name: String) -> String { iconPrefix + name }
    private static let iconPrefix = "cmux-icon:"

    /// The pack icons the chips in `text` draw.
    public static func packIcons(in text: RichText) -> Set<String> {
        var icons: Set<String> = []
        func add(_ icon: String?) { if let icon, icon.hasPrefix(iconPrefix) { icons.insert(String(icon.dropFirst(iconPrefix.count))) } }
        func see(_ piece: RichPiece?) {
            switch piece {
            case .chip(let chip): add(chip.icon)
            case .pick(let pick): add(pick.icon)
            case .clip: icons.insert("media.play")
            case .notes: icons.insert("agent.chat")
            case .sent(let picture): if picture.state == .load { icons.insert("site.permission.images") }
            case .thumb, nil: break
            }
        }
        func read(_ runs: [RichRun]) {
            for run in runs { add(run.link?.icon); see(run.piece) }
        }
        for leaf in text.leaves {
            read(leaf.runs)
            for case .paste in leaf.marks.map(\.kind) { icons.insert("agent.bot") }
            if case .strip(let strip) = leaf.kind { strip.pieces.forEach { see($0) } }
            if case .hit(let hit) = leaf.kind { add(hit.icon) }
            if case .table(let table) = leaf.kind { for row in table.rows { row.forEach(read) } }
        }
        return icons
    }

    static func isOpen(_ item: TranscriptItem) -> Bool { item.title.hasSuffix(open) }
    static func isHidden(_ item: TranscriptItem) -> Bool { item.title == hidden }
    static func isCard(_ item: TranscriptItem) -> Bool { split(item.title).title.hasPrefix(card) }
    /// An edited-files card's head, and one file of an opened edit.
    static func isEdit(_ item: TranscriptItem) -> Bool {
        item.kind == .diff && (item.title.hasPrefix("Edited ") || split(item.title).title.hasPrefix(edit))
    }
    static func isFile(_ item: TranscriptItem) -> Bool { item.kind == .diff && split(item.title).title.hasPrefix(file) }

    /// A title's room over its row, and the title without it.
    static func split(_ title: String) -> (room: Double, title: String) {
        guard title.hasPrefix(room), let end = title.dropFirst().firstIndex(of: Character(room)) else { return (0, title) }
        return (Double(title[title.index(after: title.startIndex)..<end].prefix { $0 != Character(field) }) ?? 0, String(title[title.index(after: end)...]))
    }

    /// `title` with `points` more over its row, in the scroll boxes of the opened runs `runs`.
    public static func roomed(_ title: String, _ points: Double, runs: [String] = []) -> String {
        points == 0 && runs.isEmpty ? title : room + ([String(points)] + runs).joined(separator: field) + room + title
    }

    /// The opened runs of calls whose scroll boxes (RunScroll.tsx `.cv-run-scroll`) the row is in, by their lines' ids, the
    /// outermost first (a group opened in an opened run): the rows of one box follow each other.
    public static func runs(_ item: TranscriptItem) -> [String] {
        guard item.title.hasPrefix(room), let end = item.title.dropFirst().firstIndex(of: Character(room)) else { return [] }
        return item.title[..<end].split(separator: Character(field)).dropFirst().map(String.init)
    }

    static func isMessage(_ item: TranscriptItem) -> Bool { item.kind == .text && split(item.title).title.hasPrefix(message) }
    static func isFold(_ item: TranscriptItem) -> Bool {
        let title = self.title(item)
        return title.hasPrefix("Worked for ") || title.hasPrefix("Failed after ") || title.hasPrefix("Stopped after ")
    }

    /// Whether a title carries the open mark, and the title without it.
    public static func isOpenTitle(_ title: String) -> Bool { title.hasSuffix(open) }
    public static func plainTitle(_ title: String) -> String {
        let title = split(title).title
        return isOpenTitle(title) ? String(title.dropLast()) : title
    }

    /// The title as drawn: without the marks.
    static func title(_ item: TranscriptItem) -> String { title(item.title) }
    static func title(_ title: String) -> String {
        var plain = plainTitle(title)
        if [unprompted, edit, file].contains(where: plain.hasPrefix) { plain.removeFirst() }
        return plain.hasSuffix(field) ? String(plain.dropLast()) : plain
    }
    static func isUnprompted(_ item: TranscriptItem) -> Bool { item.title.hasPrefix(unprompted) }
    /// A fold row of a turn with no reply (TurnRows.tsx `data-alone`).
    static func isAlone(_ item: TranscriptItem) -> Bool { plainTitle(item.title).hasSuffix(field) }

    /// A shell call's command and the row's words.
    static func shell(_ item: TranscriptItem) -> (command: String, label: String)? {
        if let page = MacAgentPanePageRow(item) { return page.command.map { ($0, page.label) } }
        return recorded(item).map { ($0.command, $0.label) }
    }

    /// Whether a call's output is a shell's, and whether its lines wrap where they have a Wrap lines button (nil: they have
    /// none, and wrap).
    static func output(_ item: TranscriptItem) -> (shell: Bool, wraps: Bool?) {
        if let page = MacAgentPanePageRow(item) { return (page.command != nil, page.wraps) }
        guard let call = recorded(item) else { return (false, nil) }
        // A table's do not until the reader flips it, any other's do.
        return (true, call.flags.contains("t") == call.flags.contains("w"))
    }

    /// The parts of ``shellTitle(_:flipped:table:)``.
    private static func recorded(_ item: TranscriptItem) -> (command: String, label: String, flags: Substring)? {
        let title = self.title(item)
        guard title.hasPrefix("Run `"), let split = title.firstIndex(of: Character(field)) else { return nil }
        let command = title[title.index(title.startIndex, offsetBy: 5)..<split].dropLast()
        let rest = title[title.index(after: split)...].split(separator: Character(field), omittingEmptySubsequences: false)
        return (String(command), String(rest.first ?? ""), rest.count > 1 ? rest[1] : "")
    }

    /// A shell call's title with its flags, its open mark kept; any other title as it is. `w`: the reader flipped its
    /// output's Wrap lines; `t`: its output is a table (``MacAgentPanePresenter/outputWraps(_:)``, which reads every
    /// row: an output line is laid out with only its own).
    public static func shellTitle(_ title: String, flipped: Bool, table: Bool) -> String {
        let plain = plainTitle(title)
        guard plain.hasPrefix("Run `") else { return title }
        var parts = plain.split(separator: Character(field), omittingEmptySubsequences: false).prefix(2).map(String.init)
        let flags = (flipped ? "w" : "") + (table ? "t" : "")
        if !flags.isEmpty { parts.append(flags) }
        return parts.joined(separator: field) + (isOpenTitle(title) ? open : "")
    }

    /// A message's title with the code cards the reader wraps.
    public static func wrapTitle(_ title: String, cards: [Int]) -> String {
        let plain = title.prefix { $0 != Character(wrapped) }
        return cards.isEmpty ? String(plain) : String(plain) + wrapped + cards.sorted().map(String.init).joined(separator: ",")
    }

    /// Whether the reader wraps the code card whose fence opens at `card`.
    static func wraps(_ item: TranscriptItem, card: Int) -> Bool { wrapped(item.title).contains(card) }

    /// The cards ``wrapTitle(_:cards:)`` named in `title`, which may go on with the open mark.
    static func wrapped(_ title: String) -> Set<Int> {
        guard let mark = title.lastIndex(of: Character(wrapped)) else { return [] }
        return Set(title[title.index(after: mark)...].prefix { $0 == "," || $0.isNumber }.split(separator: ",").compactMap { Int($0) })
    }

    /// A card's fields: its kind first.
    static func fields(_ item: TranscriptItem) -> [String] {
        plainTitle(item.title).dropFirst().split(separator: Character(field), omittingEmptySubsequences: false).map(String.init)
    }
}
