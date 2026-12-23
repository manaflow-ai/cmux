import CmuxMetalTranscriptCore
import Foundation

/// A one-line row the agent page drew (webviews `acpmux/metalRows`), as the item's title carries it to the presenter: the
/// words are the page's own, already localized and shortened, and only its time ticks here. The host makes the title
/// (``title``); a header block reads it back (``init(_:)``).
public struct MacAgentPanePageRow: Equatable, Sendable {
    /// How a part of an opened server call as it came, or of a script, is drawn (McpCallRows.tsx).
    public enum Part: Character, CaseIterable, Sendable {
        /// Its answer, as any call's output is; what it was asked, and what a script logged; a script, and the value it gave back;
        /// the calls a script made, a line each.
        case output = "o", asked = "q", code = "k", lines = "u"
    }

    public enum Kind: String, Sendable {
        /// A call, a group of calls, a run or a thought.
        case line
        /// A turn's "Worked for" line, or its ticking "Working for".
        case head
        /// The running turn's status line, the last row.
        case live
        /// Any other row's words, and a timestamp line with no prompt under it.
        case note, date
        /// One argument of an opened call, and what the call returned (MacAgentPaneToolDetail).
        case field, result
        /// What a file search found (MacAgentPaneFound).
        case found
    }

    /// Words around a time counted from `base` (ms since 1970), not drawn before it counts `from` ms.
    public struct Clock: Equatable, Sendable {
        public var before: String, after: String, base: Double, from: Double

        public init(before: String, after: String, base: Double, from: Double = 0) {
            self.before = before; self.after = after; self.base = base; self.from = from
        }
    }

    /// What came since the reader looked: "3 new messages", and "New" where that has no room.
    public struct News: Equatable, Sendable {
        public var label: String, word: String

        public init(label: String, word: String) { self.label = label; self.word = word }
    }

    /// What stands at the end of a call's line, before its time (``MacAgentPanePresenter/callEnd(_:right:top:context:)``).
    public struct Marks: Equatable, Sendable {
        /// The address of the page it serves, and what is read out for that; what the dot of a result not seen yet means; the words for
        /// a call the reader approved.
        public var page = "", opens = "", fresh = "", approved = ""

        public init() {}
    }

    public var kind: Kind
    public var label = "", icon = ""
    /// Over a `field` or a `result`: the heading of its card. A `result`'s ``word`` names its Copy.
    public var head = ""
    /// Of a `result` that is a part of a call: what is under its heading, which is small there and close over it.
    public var part: Part?
    /// After the label in the failure red ("Failed").
    public var word = ""
    /// Lines added and removed ("+12", "-3").
    public var counts: [String] = []
    public var clock: Clock?
    public var marks = Marks()
    /// A shell call's command, for its card once open.
    public var command: String?
    /// Around the command in that card: the folder it ran in, how long it took, and a failed one's "Exit code 1". A thought's
    /// time stands at its row's end.
    public var folder = "", took = "", exit = ""
    /// A press opens or closes it.
    public var toggles = false
    /// A turn's line with no reply under it: closed, it draws no rule.
    public var alone = false
    /// Whether its output's lines wrap, where the page has a Wrap lines button on them; nil: it has none, and they do.
    public var wraps: Bool?
    /// Its opened text is a thought: prose, not a call's output.
    public var thought = false

    /// Words under a bubble, at its right edge: how it was sent, or its Send now.
    public var trailing = false
    /// How far before the edge those end, for the prompt's buttons, which come beside them.
    public var past: Double?
    /// A line over an opened run of calls one of which still runs: the run's box stays at its newest line.
    public var follows = false
    /// A step of an opened run: what it opens starts right under it (``MacAgentPanePresenter/foldAir(_:page:)``).
    public var step = false
    /// Of a thought: its line is a heading, and a blank line parts it from the rest.
    public var heading = false, gap = false
    /// A field in the card of the one over it, and one that another follows in it; its value is prose.
    public var joins = false, more = false, prose = false
    /// Of a `note` around an opened call's cards: the call's machine name over them, and under them the button that shows the call as
    /// it came.
    public var names = false, raw = false
    /// Under the card of an output that is Markdown: the words of the button that shows it as it came, and whether it does now.
    public var source = "", asCame = false
    /// Of a `note`, the line over what came since the reader looked; of a `head`, that begins with it, and its own rule says so.
    public var news: News?
    /// The code cards in it whose lines the reader wraps (``MacAgentPaneMarks/wrapTitle(_:cards:)``).
    public var wrapped: Set<Int> = []

    public init(kind: Kind) { self.kind = kind }

    private static let flags: [(Character, WritableKeyPath<MacAgentPanePageRow, Bool>)] = [
        ("t", \.toggles), ("a", \.alone), ("h", \.thought), ("e", \.trailing), ("l", \.follows), ("s", \.step), ("d", \.heading),
        ("g", \.gap), ("j", \.joins), ("m", \.more), ("p", \.prose), ("n", \.names), ("r", \.raw), ("c", \.asCame),
    ]

    /// The item's title, without the open mark.
    public var title: String {
        let flags = String(Self.flags.filter { self[keyPath: $0.1] }.map(\.0)) + (wraps.map { $0 ? "w" : "b" } ?? "") + (part.map { String($0.rawValue) } ?? "")
        let time = clock.map { "\($0.base) \($0.from)" } ?? ""
        let parts = [kind.rawValue, flags, icon, label, word, counts.joined(separator: " "), time, clock?.before ?? "",
                     clock?.after ?? "", command == nil ? "" : "c", command ?? "", folder, took, exit, head, source, past.map { String($0) } ?? "",
                     news?.label ?? "", news?.word ?? "", marks.page, marks.opens, marks.fresh, marks.approved]
        // The wrapped cards are last: their mark is one of the title's own.
        return MacAgentPaneMarks.wrapTitle(MacAgentPaneMarks.page + (parts.map(Self.plain) + [""]).joined(separator: MacAgentPaneMarks.field), cards: Array(wrapped))
    }

    init?(_ item: TranscriptItem) {
        guard item.kind == .tool else { return nil }
        let plain = MacAgentPaneMarks.plainTitle(item.title)
        guard plain.hasPrefix(MacAgentPaneMarks.page) else { return nil }
        let parts = plain.dropFirst().split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 24, let kind = Kind(rawValue: parts[0]) else { return nil }
        self.kind = kind
        for (flag, path) in Self.flags where parts[1].contains(flag) { self[keyPath: path] = true }
        wraps = parts[1].contains("w") ? true : parts[1].contains("b") ? false : nil
        part = Part.allCases.first { parts[1].contains($0.rawValue) }
        (icon, label, word) = (parts[2], parts[3], parts[4])
        counts = parts[5].split(separator: " ").map(String.init)
        let time = parts[6].split(separator: " ").compactMap { Double($0) }
        if time.count == 2 { clock = Clock(before: parts[7], after: parts[8], base: time[0], from: time[1]) }
        command = parts[9].isEmpty ? nil : parts[10]
        (folder, took, exit, head, source) = (parts[11], parts[12], parts[13], parts[14], parts[15])
        past = Double(parts[16])
        if !parts[17].isEmpty { news = News(label: parts[17], word: parts[18]) }
        (marks.page, marks.opens, marks.fresh, marks.approved) = (parts[19], parts[20], parts[21], parts[22])
        wrapped = MacAgentPaneMarks.wrapped(plain)
    }

    /// Words without the title's own marks.
    private static func plain(_ words: String) -> String {
        guard words.unicodeScalars.contains(where: { (0x14...0x1F).contains($0.value) }) else { return words }
        return String(String.UnicodeScalarView(words.unicodeScalars.map { (0x14...0x1F).contains($0.value) ? " " : $0 }))
    }

    /// The row's words at `now`: its label, or its clock's with the time.
    func words(at now: Double) -> String {
        guard let clock, label.isEmpty else { return label }
        return clock.before + Self.duration(now - clock.base) + clock.after
    }

    /// A line's time beside its label at `now`: nothing before its clock's `from`.
    func time(at now: Double) -> String? {
        guard let clock, !label.isEmpty, now - clock.base >= clock.from else { return nil }
        return clock.before + Self.duration(now - clock.base) + clock.after
    }

    /// The widest time of `time`'s shape (ui/Typography.tsx `clockSizer`): two digits a unit, and always the lower units.
    static func widest(_ time: String) -> String {
        if let hours = time.firstIndex(of: "h") { return String(repeating: "0", count: max(2, time.distance(from: time.startIndex, to: hours))) + "h 00m 00s" }
        return time.contains("m") ? "00m 00s" : "00s"
    }

    /// When its time next reads otherwise.
    func nextTick(after now: Double) -> Double? {
        guard let clock else { return nil }
        let shown = now - clock.base
        if !label.isEmpty, shown < clock.from { return clock.base + clock.from }
        return clock.base + ((max(0, shown) / 1000).rounded(.down) + 1) * 1000
    }

    /// A time as the page writes it (turns.ts `formatDuration`): "13s", "1m 30s", "1h", "0s".
    public static func duration(_ ms: Double) -> String {
        let total = Int(max(0, ms) / 1000)
        let parts = [(total / 3600, "h"), (total % 3600 / 60, "m"), (total % 60, "s")]
        let words = parts.filter { $0.0 > 0 }.map { "\($0.0)\($0.1)" }
        return words.isEmpty ? "0s" : words.joined(separator: " ")
    }
}
