import CoreGraphics
import Foundation

/// One piece of a reply its host read already (the agent page parses its own Markdown): a paragraph, a list item's words, a
/// heading, a code card, a table or a rule, at its place in the column however deep it is nested. An item with leaves
/// (``TranscriptItem/leaves``) is drawn from them; its `text` is then their words as drawn, one leaf's after another's, and
/// no Markdown is read.
///
/// The room between two leaves is all on the lower one, so a reply that grows never changes a leaf that stands.
public struct RichLeaf: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case paragraph
        case heading(Int)
        case rule
        case code(RichCode)
        case table(RichTable)
        /// A picture, or some in a row; the leaf's text is their captions, one a line.
        case pictures([RichPicture])
        /// A chart's card, but for its source. Its text is why there is no picture.
        case chart(RichChart)
        /// What a prompt was sent with, apart from its words. It has no text.
        case strip(RichStrip)
        /// One row of what a search found.
        case hit(RichHit)
        /// One of the notes at a reply's end. `first`: with the section's line over it.
        case note(first: Bool)
    }

    /// The bar beside a quote, along the part of it the leaf draws.
    public struct Bar: Sendable, Equatable {
        public var x: CGFloat
        /// How far over the leaf's words it starts.
        public var rise: CGFloat
        /// The quote's first and last leaf: the bar's round ends.
        public var first: Bool, last: Bool
        public init(x: CGFloat, rise: CGFloat, first: Bool, last: Bool) { self.x = x; self.rise = rise; self.first = first; self.last = last }
    }

    /// What stands before a list item's words.
    public struct Mark: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// By the list's depth.
            case bullet(Int)
            case number(String)
            case task(done: Bool)
            /// A note's number, set against its words.
            case note(String)
            /// Over the words: whose paste they are.
            case paste(String)
        }
        public var kind: Kind
        /// The item's left edge, in the column, and how far over the leaf's words the item starts.
        public var x: CGFloat, rise: CGFloat
        public init(_ kind: Kind, x: CGFloat, rise: CGFloat) { self.kind = kind; self.x = x; self.rise = rise }
    }

    /// A list item or a quote a leaf is in, for a copy, which writes them again. `place`: where the list or the quote is in
    /// the message.
    public enum Box: Sendable, Equatable {
        case quote(place: String)
        /// `first`: the list's first number; nil: bullets. `index`: which of its items.
        case item(place: String, first: Int?, index: Int)

        /// Whether both are of one list, or are one quote.
        func shares(_ other: Box) -> Bool {
            switch (self, other) {
            case (.quote(let a), .quote(let b)): a == b
            case (.item(let a, _, _), .item(let b, _, _)): a == b
            default: false
            }
        }
    }

    public var kind: Kind
    /// Its bytes in the item's text.
    public var start = 0, end = 0
    /// How far in from the column's left edge it starts.
    public var left: CGFloat = 0
    /// The room over it, and under it when its quote or its message ends there.
    public var above: CGFloat = 0, tail: CGFloat = 0
    public var bars: [Bar] = []
    public var marks: [Mark] = []
    /// Its words by how they are drawn, in order; a table's are in its cells.
    public var runs: [RichRun] = []
    /// The lists and quotes it is in, the outermost first, and whether its words are a list item's own, in no paragraph.
    public var within: [Box] = [], own = false
    /// A heading as large as the words around it.
    public var flat = false
    /// Its message's bubble starts with it, under what stands over that (``isOver``).
    public var opens = false
    /// The last words of its message's bubble, with things it was sent with under them (``isUnder``): a long prompt's fold ends
    /// here.
    public var endsWords = false
    /// Its one run is an equation with a line of its own, between the leaves around it.
    public var isEquation = false
    /// Words exactly as they were typed, their spaces and line ends too. `goesOn`: they go on from the typed ones before, a line
    /// down. Long text is in several leaves so that what is out of sight is not laid out.
    public enum Typed: Sendable, Equatable { case starts, goesOn }
    public var typed: Typed?

    public init(_ kind: Kind) { self.kind = kind }

    /// Whether it stands over its message's bubble.
    public var isOver: Bool { if case .strip(let strip) = kind { strip.over } else { false } }
    /// Who its message is from, when it says that.
    public var sender: RichSender? { if case .strip(let strip) = kind, case .sender(let sender)? = strip.pieces.first { sender } else { nil } }
    /// Whether it is a row of what its message was sent with, in the bubble under all of its words. Picks are among them.
    public var isUnder: Bool { if case .strip(let strip) = kind { !strip.over && strip.look != .picks } else { false } }

    /// What stands among its words.
    public var pieces: [RichPiece] { runs.compactMap(\.piece) }

    /// Whether `other` is drawn the same, its own words aside.
    func frames(as other: RichLeaf) -> Bool {
        kind == other.kind && left == other.left && above == other.above && tail == other.tail
            && bars == other.bars && marks == other.marks && runs == other.runs && within == other.within && own == other.own && flat == other.flat
            && isEquation == other.isEquation && opens == other.opens && endsWords == other.endsWords && typed == other.typed
    }
}

/// Words drawn one way.
public struct RichRun: Sendable, Equatable {
    public struct Style: OptionSet, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        public static let bold = Style(rawValue: 1), italic = Style(rawValue: 2), struck = Style(rawValue: 4), code = Style(rawValue: 8)
        /// Over the line and smaller (a footnote's number).
        public static let raised = Style(rawValue: 16)
        /// TeX as written.
        public static let math = Style(rawValue: 32)
        /// The quieter words after a chip's own (the machine it is on).
        public static let quiet = Style(rawValue: 64)
        /// In the code face with no fill of its own (a commit).
        public static let mono = Style(rawValue: 128)
        /// In the regular weight whatever is around it (a chip in a heading).
        public static let regular = Style(rawValue: 256)
    }

    /// Their length in the item's text, bytes.
    public var length: Int
    public var style: Style
    public var link: RichLink?
    /// In place of words: the run has no length then.
    public var piece: RichPiece?
    /// The equation its words are the source of.
    public var equation: Equation?

    public init(length: Int, style: Style = [], link: RichLink? = nil) { self.length = length; self.style = style; self.link = link }

    public init(_ piece: RichPiece) { length = 0; style = []; self.piece = piece }

    /// `equation`, whose source is `length` long in the item's text.
    public init(_ equation: Equation, length: Int) {
        self.init(length: length, style: .math, link: RichLink(look: .words, copy: equation.source))
        self.equation = equation
    }
}

/// Where words lead, and how a chip is drawn.
public struct RichLink: Sendable, Equatable {
    /// The address, which a copy keeps too.
    public var href: String?
    /// The host's action for a click, in place of opening the address.
    public var press: String?
    /// The atlas name of the icon before the words.
    public var icon: String?
    /// The tooltip.
    public var title: String?
    /// What a copy writes in place of the words.
    public var copy: String?
    public enum Look: UInt8, Sendable {
        /// In the link's colour, underlined.
        case link
        /// The same as one box in its line (a pull request).
        case reference
        /// One box in the text's own colour over a dotted line: a file, a folder. `away`: another machine's, quieter.
        case place, away
        /// On a wash of the text's colour: a chat, a workspace.
        case badge
        /// In the link's colour alone (a skill's name in a prompt).
        case command
        /// Muted (a file only its own app opens).
        case quiet
        /// A footnote's number.
        case note
        /// As the words around it.
        case words
    }
    public var look: Look

    public init(look: Look = .link, href: String? = nil, press: String? = nil, icon: String? = nil, title: String? = nil, copy: String? = nil) {
        self.look = look; self.href = href; self.press = press; self.icon = icon; self.title = title; self.copy = copy
    }
}

/// A code card.
public struct RichCode: Sendable, Equatable {
    /// Its tag as typed, and the words of its header (nil: it has none).
    public var tag: String, label: String?
    /// In one colour (a fence still open).
    public var plain: Bool
    /// Box-drawing characters: its lines touch.
    public var diagram: Bool
    /// Not nil: it has Wrap lines (whether they do is the reader's, kept with the message).
    public var wraps: Bool?
    /// It has Open preview.
    public var panel: Bool
    /// Where its block is in the message, for its buttons.
    public var place: String
    /// Its colours, once its host read them; the presenter reads it itself until then.
    public var ink: CodeInk?
    /// It is the lower part of a chart's card (``RichChart``): square over there, and as round as that card at its foot.
    public var hangs = false
    public init(tag: String, label: String? = nil, plain: Bool = false, diagram: Bool = false, wraps: Bool? = nil, panel: Bool = false, place: String = "") {
        self.tag = tag; self.label = label; self.plain = plain; self.diagram = diagram; self.wraps = wraps; self.panel = panel; self.place = place
    }
}

/// A table's cells. Its text is what a page's own copy of one writes: a tab between cells, a newline between rows.
public struct RichTable: Sendable, Equatable {
    /// Whether the first row is the header.
    public var header: Bool
    /// Where each column's words sit: 0 left, 0.5 center, 1 right.
    public var aligns: [CGFloat]
    public var rows: [[[RichRun]]]
    /// Where its block is in the message, for its buttons.
    public var place: String
    public init(header: Bool, aligns: [CGFloat], rows: [[[RichRun]]], place: String = "") {
        self.header = header; self.aligns = aligns; self.rows = rows; self.place = place
    }
}

/// Leaves and their words.
public struct RichText: Sendable, Equatable {
    public var leaves: [RichLeaf] = []
    public var text: [UInt8] = []
    public init() {}

    /// `other` after these.
    public mutating func append(_ other: RichText) {
        let base = text.count
        leaves.reserveCapacity(leaves.count + other.leaves.count)
        for var leaf in other.leaves {
            leaf.start += base
            leaf.end += base
            leaves.append(leaf)
        }
        text += other.text
    }

    /// Puts `new` in the place of leaves `range`.
    public mutating func replace(_ range: Range<Int>, with new: RichText) {
        let start = range.lowerBound < leaves.count ? leaves[range.lowerBound].start : text.count
        let end = range.upperBound < leaves.count ? leaves[range.upperBound].start : text.count
        let moved = new.text.count - (end - start)
        text.replaceSubrange(start..<end, with: new.text)
        leaves.replaceSubrange(range, with: new.leaves.map { leaf in
            var leaf = leaf
            leaf.start += start
            leaf.end += start
            return leaf
        })
        guard moved != 0 else { return }
        for index in (range.lowerBound + new.leaves.count)..<leaves.count {
            leaves[index].start += moved
            leaves[index].end += moved
        }
    }
}

public extension TranscriptItem {
    init(id: String, role: Role, kind: Kind, title: String = "", rich: RichText) {
        self.init(id: id, role: role, kind: kind, title: title, text: rich.text)
        leaves = rich.leaves
    }

    /// The leaf `block` draws (a part of); nil when the item is Markdown.
    func leaf(of block: Block) -> RichLeaf? {
        guard block.kind != .toolHeader, let leaves, !leaves.isEmpty else { return nil }
        // A layout's own copy of the item has only its block's leaf (`TranscriptDocument.snapshot`).
        return leaves.count == 1 ? leaves[0] : leaves.indices.contains(Int(block.extra)) ? leaves[Int(block.extra)] : nil
    }
}

extension BlockScanner {
    /// The blocks of leaves from `first` on: one each, and one a line of a code card. ``Block/extra`` is the leaf's index.
    static func scan(_ leaves: [RichLeaf], _ text: [UInt8], itemIndex: Int32, from first: Int, into blocks: inout [Block]) {
        for index in first..<max(first, leaves.count) {
            let leaf = leaves[index], extra = Int32(index)
            func add(_ kind: BlockKind, flags: BlockFlags = [], meta: Int = 0) {
                blocks.append(Block(item: itemIndex, kind: kind, flags: flags, meta: UInt16(meta), start: Int32(leaf.start), end: Int32(leaf.end), extra: extra))
            }
            switch leaf.kind {
            case .paragraph:
                // As typed, it is no paragraph of its own (``TranscriptSelection/pageBreak(after:before:)``).
                let typed: BlockFlags = leaf.typed == nil ? [] : .literal
                guard let mark = leaf.marks.last else { add(.paragraph, flags: typed); continue }
                if case .bullet(let depth) = mark.kind { add(.listItem, meta: min(depth, 6)) }
                else if case .number = mark.kind { add(.listItem, flags: .ordered) }
                else if case .paste = mark.kind { add(.paragraph, flags: typed) }
                else { add(.listItem) }
            case .note: add(.listItem, flags: .ordered)
            case .heading(let level): add(.heading, meta: level)
            case .rule: add(.rule)
            case .pictures, .chart, .strip, .hit: add(.paragraph)
            case .table: add(.table)
            case .code(let code):
                let language = CodeLanguage(tag: ArraySlice(Array(code.tag.utf8))).rawValue
                var flags: BlockFlags = code.diagram ? [.firstInGroup, .diagram] : .firstInGroup
                text.withUnsafeBufferPointer { buffer in
                    let words = UnsafeBufferPointer(rebasing: buffer[0..<min(leaf.end, buffer.count)])
                    var offset = leaf.start
                    while true {
                        let end = offset < words.count ? lineEnd(words, from: offset) : words.count
                        if end >= words.count { flags.insert(.lastInGroup) }
                        blocks.append(Block(item: itemIndex, kind: .codeLine, flags: flags, meta: language, start: Int32(offset), end: Int32(end), extra: extra))
                        flags.remove(.firstInGroup)
                        guard end < words.count else { break }
                        offset = end + 1
                    }
                }
            }
        }
    }
}
