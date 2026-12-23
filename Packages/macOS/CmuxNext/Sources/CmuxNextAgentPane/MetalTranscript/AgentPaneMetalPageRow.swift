import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// One row of the transcript as the agent page draws it, sent to the app by the page (webviews
/// `acpmux/metalRows/schema.ts`, which says what each field is): the words are the page's own, already localized and
/// shortened, its folds are applied, and the order is the transcript's.
nonisolated struct AgentPaneMetalPageRow: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case prompt, text, line, diff, field, result, found, head, live, edit, error, received, body, footer, note, face, end
    }

    struct Clock: Codable, Equatable, Sendable {
        var before: String
        var after: String
        var base: Double
        var from: Double?
    }

    struct Button: Codable, Equatable, Sendable {
        var id: String
        var label: String
        var icon: String?
        var primary: Bool?
        var disabled: Bool?
        /// What its tooltip says when that is not `label`, and what VoiceOver says of it when asked for more.
        var tip: String?
        var help: String?
        /// Whether it is set now, or opens a menu.
        var on: Bool?
        var menu: Bool?
    }

    /// Of a prompt that may be too long to show whole, which the view measures: the words of the line under it. `head`: its
    /// `text` is only the start of its words until it is open; `rows`, the lines it then shows when that is not twenty. Of a `found`: `rows` of it show until the reader opens it, which
    /// the page is not told. Nor is it of an output's, whose end shows until then: `tail`, its most lines and characters. But of one
    /// that is Markdown the page sends what shows: `press` is its action, `open` whether all of it does.
    struct Fold: Codable, Equatable, Sendable {
        var more: String
        var less: String
        var head: Bool?
        var rows: Int?
        var tail: [Int]?
        var press: String?
        var open: Bool?
    }

    /// The page a call serves, by its address `words`, a press on which is the action `page`; what a dot means that says its result has
    /// not been seen; the words for a call the reader approved.
    struct Marks: Codable, Equatable, Sendable {
        struct Page: Codable, Equatable, Sendable { var label: String, words: String }
        var page: Page?
        var fresh: String?
        var approved: String?

        var drawn: MacAgentPanePageRow.Marks {
            var marks = MacAgentPanePageRow.Marks()
            (marks.page, marks.opens, marks.fresh, marks.approved) = (page?.words ?? "", page?.label ?? "", fresh ?? "", approved ?? "")
            return marks
        }
    }

    struct Editing: Codable, Equatable, Sendable { var h: Double }

    /// What came since the reader looked: its words, and the shorter ones for a narrow pane.
    struct News: Codable, Equatable, Sendable { var label: String, word: String }

    var id: String
    var v: Int
    var k: Kind
    /// The transcript row it is a line of, when that is not its id, and the record that row was made by: what the reader's
    /// place is kept by (``AgentPaneScrollAnchor``).
    var row: String?
    var seq: Int?
    /// The gap React leaves over the first row its transcript row makes; of what stands under a prompt, over it in the prompt's own
    /// row; of the `end`, the room it is. None on a chat's first, on one that stands in the gap of the row under it, and in what an
    /// older build kept.
    var above: Double?
    /// It takes no room: what stands in the gap under a prompt's bubble, and a footer whose buttons only come under the pointer.
    var quiet: Bool?
    /// The opened runs of calls whose scroll boxes it is in, by their lines' ids, the outermost first.
    var run: [String]?
    /// Of a thought's line: it is a heading, and a blank line parts it from its text.
    var heading: Bool?
    var gap: Bool?
    /// The line over a run, while one of the run's calls still runs.
    var follows: Bool?
    var text: String?
    /// In place of `text`: the message as the page drew it, its Markdown read and its chips resolved.
    var md: PageReply?
    /// Something in `md` waits for an answer the page has not asked for (a file's place, a chat's name): the app says once
    /// that the reader is near.
    var asks: Bool?
    /// Of a prompt with no words while the page's editor of them is open (``AgentPaneMetalPageEditor``): how tall that is.
    var editing: Editing?
    var label: String?
    var icon: String?
    var state: String?
    var word: String?
    var counts: [String]?
    var clock: Clock?
    var toggle: String?
    var open: Bool?
    var cmd: String?
    /// Its colours, as pairs of a length (UTF-16) and a style (``AgentPaneMetalPageBatch/Ink``); past them it is plain.
    var cmdInk: [Int]?
    var folder: String?
    var took: String?
    var exit: String?
    /// A `field` or a `result`: the heading over its card, and how a field's value reads (`prose`, `value`, `tree`,
    /// `markdown`).
    var head: String?
    var look: String?
    /// Of a `result` that is a part of a call as it came or of a script: `call` or, of the one its Raw opened, `raw`; and its colours,
    /// as an ``AgentPaneMetalPageBatch/Ink``'s `runs`.
    var part: String?
    var textInk: [Int]?
    /// Of an output that is Markdown, its `md` beside its `text`: the words of the button that shows the one for the other, which
    /// the page is not told.
    var raw: String?
    /// Of a call's line: what the call returned or wrote, all of them once it is open and one, small at its end, while it is not.
    var pictures: [PagePicture]?
    var buttons: [Button]?
    /// What the pointer's rest on its line brings up: of an `edit` the path of its one file, of a turn's retry why it is one.
    var tip: String?
    /// Of an `edit` that is closed: what its counts give way to under the pointer, a press on its head opening it.
    var view: String?
    var date: String?
    var fold: Fold?
    /// Of a `head`: what came since the reader looked begins with it.
    var news: News?
    /// What a prompt was sent with, over its bubble. With no `text` and no `md` it has no bubble.
    var over: [PageBand]?
    /// Of a prompt the Chief sent for the person: who sent it.
    var from: PageSender?
    var alone: Bool?
    var shown: Bool?
    var trailing: Bool?
    var joins: Bool?
    var more: Bool?
    /// A `diff`: its edits with no line numbers (their place in the file is not known), the words for one that changes no
    /// line, and whether it is one of a group's, set in beside the group's hairline.
    var bare: [Int]?
    var none: String?
    var inset: Bool?
    /// How far in from the column's left it stands, with all it draws: a sent message's call under its Raw.
    var indent: Double?
    /// Whether an opened card's lines (a `diff`'s, a call's output) wrap now, by the reader's one choice for its kind. With it
    /// the card has a Wrap lines button, the action `wrap`; without, none, and its lines wrap.
    var wrap: Bool?
    var tone: Int?
    var at: Double?
    /// Of a `received`: its sender's name opens their chat, the action `sender`, and this is what that button is called.
    var sender: String?
    /// Of a call's line: the part of its `label` that Find reads, from and to (UTF-16). The rest, and any other line, is a
    /// summary of what the call holds, which Find leaves out.
    var find: [Int]?
    /// The row as the page laid it out, or its line without what that opens to: drawn in place of the app's own drawing of it. Its
    /// other fields say what it is all the same.
    var face: RowFace?
    /// The words of its `label` that the page has a hover card about.
    var facts: [Fact]?
    /// What stands at the end of a call's line, before its time.
    var marks: Marks?
    struct Fact: Decodable, Encodable, Equatable, Sendable { var at: [Int] }

    /// What it opens shows: a line's output is in the line's own row, any other row is there only then.
    var isOpened: Bool { k != .line || open == true }

    /// A footer with nothing in it is only where React's buttons come under the pointer.
    var takesNoLine: Bool { k == .footer && (quiet == true || (buttons ?? []).isEmpty && (word ?? "").isEmpty) }
    /// The page's own card under a call's line (webviews metalRows/callCards.ts), as tall as it says, its room with it: what follows
    /// stands as right under the line.
    var isUnderCall: Bool { k == .text && look == "card" }

    /// It is the line over what came since the reader looked, whose words are its own, or the header that has it.
    var since: News? { isSince ? News(label: label ?? "", word: word ?? "") : news }
    var isSince: Bool { k == .note && look == "new" }

    /// The transcript row it draws; nil for the room under the last one.
    var made: AgentPaneMetalPlace.Row? { k == .end ? nil : .init(row: row ?? id, seq: seq) }

    /// Its words by leaf: what the page read, and a prompt with more to it than words.
    var rich: RichText? {
        guard k == .prompt, fold != nil || over != nil || from != nil else { return md?.rich }
        let words = text.flatMap { $0.isEmpty ? nil : [PageBlock.typed(PageWords([PageSpan($0)]))] }
        return (md ?? PageReply(words ?? [])).prompt(under: over ?? [], from: from)
    }
}

/// One post of the page's (`MetalBatch`): what changed in its list, in order. `part`: more of the same change follows, and
/// the list is shown only once the last part is in.
nonisolated struct AgentPaneMetalPageBatch: Decodable, Sendable {
    struct Op: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case splice, text, md, code }
        var op: Kind
        var at: Int
        var remove: Int?
        var rows: [AgentPaneMetalPageRow]?
        var id: String?
        var add: String?
        /// An `md`: the message's blocks from `from` to `to` (none: its end) are `md` now.
        var from: Int?
        var to: Int?
        var md: [PageBlock]?
    }

    /// The colours of a row's code, asked for (``AgentPaneMetalPageInks``): of the card at `at` in its message (as `block:PLACE`
    /// names it), or of its patch (""). `n`: how long the text they were read from was, UTF-16. `runs`: as ``CodeInk`` reads them.
    struct Ink: Decodable, Sendable {
        var id: String
        var at: String
        var n: Int
        var runs: [Int]
    }

    /// A picture a prompt was sent with, asked for by its `id` (``RichPicture/sent(_:)``): how large it draws, and a copy of it
    /// at most twice that as a data URL. No `data`: it cannot be read.
    struct Picture: Decodable, Sendable {
        var id: String
        var w: Double
        var h: Double
        var data: String?
    }

    /// The chat: its session, or `<session>:subagent:<id>` while the page shows one of its subagents.
    var s: String
    /// The list; a new number starts an empty one.
    var g: Int
    /// This post's place in it, from 0.
    var n: Int
    var part: Bool?
    var count: Int
    var ops: [Op]
    /// The reader sent a prompt from the page's composer: the view goes to the chat's end, even from far up.
    var sent: Bool?
    /// Whether the chat goes on after the list's last row, when that changed; none before it was told: it does not.
    var goesOn: Bool?
    var ink: [Ink]?
    var pics: [Picture]?
    /// Equations asked for, or beside the rows they are in, and the fonts they draw with (``AgentPaneMetalPageEquations``).
    var math: [MacPageEquation]?
    var fonts: [MacPageFont]?
    /// Find in Chat as it is from this post on; none: as it was.
    var find: Find?
    /// The colours of the page's theme, with a list's first post and whenever they change.
    var colors: MacPageColors?
    /// What of the page's look the app draws in, told as its colours are.
    var look: MacPageLook?
    /// The colours of its rows' faces from place `from` on, each as red, green and blue of 255 and how much of it shows.
    var paints: Paints?
    struct Paints: Decodable, Sendable { var from: Int, list: [[Double]] }
    /// The comments on its replies' words, with a list's first post and whenever they change.
    var notes: Notes?
    /// What to bring into view once its rows are in.
    var go: Go?

    /// Whether these are rows of the chat `session`'s pane.
    static func shows(_ list: String, session: String?) -> Bool {
        guard let session else { return false }
        return list == session || list.hasPrefix(session + ":subagent:")
    }
}
#endif
