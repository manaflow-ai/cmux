import CoreGraphics

/// What stands among a message's words in a box of its own (``RichRun/piece``): a picture written into a sentence, and what
/// a prompt was sent with, each where the person put it.
public enum RichPiece: Sendable, Equatable {
    /// A reply's picture. It hangs from the top of its line.
    case thumb(RichPicture)
    /// A picture a prompt was sent with, at most as large as its `size`. In the middle of its line, as the ones below.
    case sent(RichPicture)
    /// A clip a prompt was sent with, by its still, which fills its `size`; and how long it is.
    case clip(RichPicture, time: String?)
    case chip(RichChip)
    case pick(RichPick)
    /// The numbers of the notes a prompt was sent with, in words.
    case notes(String)
    case sender(RichSender)
}

/// Who sent a prompt for the person: their picture or their letters, in a disc, before words that say so.
public struct RichSender: Sendable, Equatable {
    /// What its bytes are asked by.
    public var picture: String?
    public var letters: String, label: String
    public init(_ label: String, picture: String? = nil, letters: String = "") { self.label = label; self.picture = picture; self.letters = letters }
}

/// Something picked on a page or in an app: two rows of words beside a mark, and all it says under them once it is open.
public struct RichPick: Sendable, Equatable {
    /// Its icon's atlas name; or the number its pin has on the page.
    public var icon: String?, number: String?
    public var name: String, rest: String, label: String
    public var press: String?
    /// What it says and the words of the button that folds it back; nil: it is closed.
    public var open: String?, less: String

    public init(icon: String?, number: String? = nil, name: String, rest: String = "", label: String = "", press: String? = nil, open: String? = nil, less: String = "") {
        self.icon = icon; self.number = number; self.name = name; self.rest = rest; self.label = label; self.press = press; self.open = open; self.less = less
    }
}

/// A file's name on a plate of its own. `head` gives way to the plate's width, `tail` never does.
public struct RichChip: Sendable, Equatable {
    /// Its icon's atlas name.
    public var icon: String
    public var head: String, tail: String
    /// Quieter words after the name: its size.
    public var after: String?
    public var title: String?
    /// The host's action for a press; nil: it has none. `open`: what it opens to follows it.
    public var press: String?, open = false
    /// The icon of the app it came from.
    public var badge: RichBadge?

    public init(icon: String, head: String, tail: String = "", after: String? = nil, title: String? = nil, press: String? = nil, open: Bool = false) {
        self.icon = icon; self.head = head; self.tail = tail; self.after = after; self.title = title; self.press = press; self.open = open
    }
}

/// Things a prompt was sent with, in a row of their own that wraps.
public struct RichStrip: Sendable, Equatable {
    /// The page's bands: `images`, `files`, and `placed`, what the person had put among the words when they are shown over them
    /// all the same. `picks` stand under each other, among the words. `sender` is one line right over the bubble.
    public enum Look: String, Sendable { case images, files, placed, picks, sender }
    public var look: Look
    public var pieces: [RichPiece]
    /// Over the message's bubble, at its right edge; else in the bubble, under the words.
    public var over: Bool
    public init(_ look: Look, _ pieces: [RichPiece], over: Bool) { self.look = look; self.pieces = pieces; self.over = over }
}

/// A long prompt, or a long list of what a search found, shows its first lines until it is opened. Whether a prompt is long is the
/// presenter's to measure. A long output's text is only its end until then, and its card's foot has the line.
public struct RichFold: Sendable, Equatable {
    /// The words of the line under it, closed and open.
    public var more: String, less: String
    public var open: Bool
    /// It is folded however little room it takes: its text is only the start of its words, or its host says so.
    public var cut: Bool
    /// How many of its leaves show; nil: as much as its presenter has room for.
    public var rows: Int?
    /// Of a prompt: how many of its lines show; nil: as many as its presenter shows of one.
    public var lines: Int?
    public init(more: String, less: String, open: Bool, cut: Bool = false, rows: Int? = nil, lines: Int? = nil) {
        self.more = more; self.less = less; self.open = open; self.cut = cut; self.rows = rows; self.lines = lines
    }
}
