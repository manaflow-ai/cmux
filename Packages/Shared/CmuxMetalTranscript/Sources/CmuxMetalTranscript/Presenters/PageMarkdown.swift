import Foundation

/// A message's Markdown as the agent page draws it, sent as a small tree (webviews `acpmux/metalRows/schema.ts`: the `md` of a
/// row): the page parses its own Markdown and resolves its own chips once, and the app lays the result out (``PageReply``).
/// The names of the coding keys are the page's.
public indirect enum PageBlock: Equatable, Sendable {
    case paragraph(PageWords)
    case heading(Int, PageWords)
    case rule
    case quote([PageBlock])
    /// `first`: the first number; nil: bullets.
    case list(first: Int?, items: [PageListItem])
    case table(PageTable)
    case code(PageCode)
    /// Display math, as TeX.
    case math(String)
    /// Pictures and clips in a row. `compare`: two clips the page can play side by side.
    case pictures([PagePicture], compare: Bool)
    /// The notes at the message's end.
    case notes([PageNote])
    /// A prompt's words as typed, and what it was sent with among them.
    case typed(PageWords)
    /// What another agent pasted, under the line that says so (`from`), or a sent file's text once it is opened.
    case paste(String, from: String?)
    /// What a prompt was sent with that has no place among its words.
    case strip(PageBand)
    /// One file of what a search found, and its lines.
    case hits(PageHits)
    /// The lines a read found.
    case peek(PagePeek)
}

/// A file of what a search found (`hits`): `t` is its name with the folders the files do not share. `opens`: a click opens it.
public struct PageHits: Codable, Equatable, Sendable {
    // One declaration each: Swift 6.2 makes no initializer for an optional and a plain property declared together.
    public struct Line: Codable, Equatable, Sendable {
        public var n: Int?
        public var t: String
    }

    public var icon: String, t: String, path: String
    public var opens: Bool?
    /// How many matches it has, when the search only counted.
    public var count: Int?
    public var lines: [Line]
}

/// The lines a read found (`peek`): `code`, whose first line is the file's `from`; `range` says which they are.
public struct PagePeek: Codable, Equatable, Sendable {
    public var icon: String, t: String, path: String
    public var opens: Bool?
    public var range: String, from: Int, code: String
}

/// A wrapping row of what a prompt was sent with (`MetalBand`). `look`: which of the page's rows it is (``RichStrip/Look``).
public struct PageBand: Codable, Equatable, Sendable {
    public var look: String
    public var pieces: [PagePiece]
}

/// Who sent a prompt for the person, over its bubble (webviews metalRows `MetalRow.from`): what says so, after the picture `pic` its bytes
/// are asked by, or letters.
public struct PageSender: Codable, Equatable, Sendable {
    public var label: String
    public var pic: String?, text: String?
    public init(label: String, pic: String? = nil, text: String? = nil) { self.label = label; self.pic = pic; self.text = text }
}

/// What a prompt was sent with (webviews metalRows `MetalPiece`): a picture, a clip, a file, something picked on a page.
public struct PagePiece: Codable, Equatable, Sendable {
    /// `pic`, `clip`, `file`, `pick`, `notes`.
    public var p: String
    /// A picture's, which its bytes are asked by; a clip's still's.
    public var id: String?
    public var w: Double?, h: Double?
    public var label: String?, press: String?
    /// Of a picture: `wait`, `failed` (`label` says so, `word` tries again).
    public var `as`: String?
    public var word: String?
    /// How long a clip is, as drawn.
    public var time: String?
    /// Of a file: `doc`, `folder`, `key`, `archive`; its name, the end of which is never cut; its size or a note.
    /// Of a pick: the element it is and the rest of that row; the row under it.
    public var icon: String?, head: String?, tail: String?, after: String?, title: String?
    public var open: Bool?
    /// A pick's number on its page; opened, all it says and the word that folds it back.
    public var n: String?, report: String?, less: String?
    /// The app it came from: what its icon's bytes are asked by, and its name.
    public struct Badge: Codable, Equatable, Sendable { public var id: String, title: String }
    public var badge: Badge?
}

public struct PageListItem: Codable, Equatable, Sendable {
    public var i: PageWords
    /// Whether a task is done; nil: no task.
    public var task: Bool?
    public var c: [PageBlock]?
    public init(_ words: PageWords, task: Bool? = nil, children: [PageBlock]? = nil) { i = words; self.task = task; c = children }
}

public struct PageTable: Codable, Equatable, Sendable {
    /// `l`, `c`, `r` or none, by column.
    public var align: [String?]?
    /// nil: no header row is drawn.
    public var head: [PageWords]?
    public var rows: [[PageWords]]
}

public struct PageCode: Codable, Equatable, Sendable {
    public var lang: String, code: String
    /// The fence has not closed yet.
    public var open: Bool?
    /// The header's words; nil: a card with no header.
    public var label: String?
    /// Always false: it has Wrap lines.
    public var wrap: Bool?
    /// It has Open in panel.
    public var panel: Bool?
    /// How it is drawn when not as coloured code: `plain`, `tree`, `chart`, `preview`, `render`, `tour`.
    public var `as`: String?
    /// Of a chart: its card. `label` and `wrap` are then its source's.
    public var chart: PageChart?
    /// Of a preview, a render or a tour: the page draws the card itself, over the room kept for it.
    public var live: PageLive?
}

/// A card of the page's own (webviews InlinePreview.tsx, RenderCard.tsx, TourBlock.tsx): what the page calls it, and how tall it is.
public struct PageLive: Codable, Equatable, Sendable {
    public var id: String, h: Double
}

/// A chart's card (webviews DiagramBlock.tsx). The page draws the picture and sends it when it is asked for by `pic`.
public struct PageChart: Codable, Equatable, Sendable {
    public struct Tool: Codable, Equatable, Sendable {
        public var id: String, label: String
        public var icon: String?
    }

    public var label: String, pic: String
    /// The picture's size, once it is known.
    public var w: Double?, h: Double?
    /// The reader has the source open.
    public var code: Bool?
    public var error: String?
    public var tools: [Tool]?
}

public struct PageNote: Codable, Equatable, Sendable {
    public var n: Int?
    public var i: PageWords
}

/// A picture or a clip. The app loads it by `src`, as the page asks its host to, or asks the page for it by `id`.
public struct PagePicture: Codable, Equatable, Sendable {
    public var src: String, alt: String
    public var id: String?
    public var cap: String?, path: String?, kind: String?
    public var w: Double?, h: Double?
    public var `as`: String?
    public var name: String?, after: String?, word: String?, press: String?
}

/// Words in one style: a chip, a link, bold words, inline code.
public struct PageSpan: Equatable, Sendable, ExpressibleByStringLiteral {
    public var t: String
    /// The label's own spans, when it is not all plain.
    public var l: [PageSpan]?
    /// 1 bold, 2 italic, 4 struck, 8 inline code.
    public var f: Int?
    public var href: String?, chip: String?, icon: String?, after: String?, path: String?, press: String?, title: String?
    /// What a copy writes in place of `t`.
    public var copy: String?
    /// Inline math as TeX (`t` is its source); `block`: on a line of its own.
    public var tex: String?, block: Bool?
    public var claim: String?, at: Double?
    public var pic: PagePicture?
    public var piece: PagePiece?

    public init(_ t: String, f: Int? = nil, href: String? = nil, chip: String? = nil, icon: String? = nil, press: String? = nil) {
        self.t = t; self.f = f; self.href = href; self.chip = chip; self.icon = icon; self.press = press
    }

    public init(stringLiteral value: String) { self.init(value) }
}

/// Inline text: a string when all of it is plain, else its spans in order.
public struct PageWords: Equatable, Sendable, ExpressibleByStringLiteral, ExpressibleByArrayLiteral {
    public var spans: [PageSpan]
    public init(_ spans: [PageSpan]) { self.spans = spans }
    public init(stringLiteral value: String) { spans = value.isEmpty ? [] : [PageSpan(value)] }
    public init(arrayLiteral elements: PageSpan...) { spans = elements }
    var isEmpty: Bool { spans.allSatisfy { $0.t.isEmpty && $0.pic == nil && $0.piece == nil } }
}

// MARK: Coding

extension PageWords: Codable {
    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let plain = try? value.decode(String.self) { self.init(stringLiteral: plain) } else { self.init(try value.decode([PageSpan].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        if spans.isEmpty { try value.encode("") } else if spans.count == 1, spans[0].isPlain { try value.encode(spans[0].t) } else { try value.encode(spans) }
    }
}

extension PageSpan: Codable {
    private enum Key: String, CodingKey { case t, l, f, href, chip, icon, after, path, press, title, copy, tex, block, claim, at, pic, piece }

    var isPlain: Bool { self == PageSpan(t) }

    public init(from decoder: Decoder) throws {
        if let plain = try? decoder.singleValueContainer().decode(String.self) { self.init(plain); return }
        let from = try decoder.container(keyedBy: Key.self)
        self.init(try from.decode(String.self, forKey: .t))
        l = try from.decodeIfPresent([PageSpan].self, forKey: .l)
        f = try from.decodeIfPresent(Int.self, forKey: .f)
        href = try from.decodeIfPresent(String.self, forKey: .href)
        chip = try from.decodeIfPresent(String.self, forKey: .chip)
        icon = try from.decodeIfPresent(String.self, forKey: .icon)
        after = try from.decodeIfPresent(String.self, forKey: .after)
        path = try from.decodeIfPresent(String.self, forKey: .path)
        press = try from.decodeIfPresent(String.self, forKey: .press)
        title = try from.decodeIfPresent(String.self, forKey: .title)
        copy = try from.decodeIfPresent(String.self, forKey: .copy)
        tex = try from.decodeIfPresent(String.self, forKey: .tex)
        block = try from.decodeIfPresent(Bool.self, forKey: .block)
        claim = try from.decodeIfPresent(String.self, forKey: .claim)
        at = try from.decodeIfPresent(Double.self, forKey: .at)
        pic = try from.decodeIfPresent(PagePicture.self, forKey: .pic)
        piece = try from.decodeIfPresent(PagePiece.self, forKey: .piece)
    }

    public func encode(to encoder: Encoder) throws {
        if isPlain { var value = encoder.singleValueContainer(); try value.encode(t); return }
        var to = encoder.container(keyedBy: Key.self)
        try to.encode(t, forKey: .t)
        try to.encodeIfPresent(l, forKey: .l)
        try to.encodeIfPresent(f, forKey: .f)
        try to.encodeIfPresent(href, forKey: .href)
        try to.encodeIfPresent(chip, forKey: .chip)
        try to.encodeIfPresent(icon, forKey: .icon)
        try to.encodeIfPresent(after, forKey: .after)
        try to.encodeIfPresent(path, forKey: .path)
        try to.encodeIfPresent(press, forKey: .press)
        try to.encodeIfPresent(title, forKey: .title)
        try to.encodeIfPresent(copy, forKey: .copy)
        try to.encodeIfPresent(tex, forKey: .tex)
        try to.encodeIfPresent(block, forKey: .block)
        try to.encodeIfPresent(claim, forKey: .claim)
        try to.encodeIfPresent(at, forKey: .at)
        try to.encodeIfPresent(pic, forKey: .pic)
        try to.encodeIfPresent(piece, forKey: .piece)
    }
}

extension PageBlock: Codable {
    private enum Key: String, CodingKey { case b, i, n, c, items, tex, compare, label, t }

    public init(from decoder: Decoder) throws {
        let from = try decoder.container(keyedBy: Key.self), kind = try from.decode(String.self, forKey: .b)
        switch kind {
        case "p": self = .paragraph(try from.decode(PageWords.self, forKey: .i))
        case "h": self = .heading(try from.decode(Int.self, forKey: .n), try from.decode(PageWords.self, forKey: .i))
        case "hr": self = .rule
        case "q": self = .quote(try from.decode([PageBlock].self, forKey: .c))
        case "l": self = .list(first: try from.decodeIfPresent(Int.self, forKey: .n), items: try from.decode([PageListItem].self, forKey: .items))
        case "t": self = .table(try PageTable(from: decoder))
        case "c": self = .code(try PageCode(from: decoder))
        case "m": self = .math(try from.decode(String.self, forKey: .tex))
        case "i": self = .pictures(try from.decode([PagePicture].self, forKey: .items), compare: try from.decodeIfPresent(Bool.self, forKey: .compare) ?? false)
        case "f": self = .notes(try from.decode([PageNote].self, forKey: .items))
        case "w": self = .typed(try from.decode(PageWords.self, forKey: .i))
        case "strip": self = .strip(try PageBand(from: decoder))
        case "hits": self = .hits(try PageHits(from: decoder))
        case "peek": self = .peek(try PagePeek(from: decoder))
        case "paste": self = .paste(try from.decode(String.self, forKey: .t), from: try from.decodeIfPresent(String.self, forKey: .label))
        default: throw DecodingError.dataCorruptedError(forKey: .b, in: from, debugDescription: "no block is \(kind)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var to = encoder.container(keyedBy: Key.self)
        switch self {
        case .paragraph(let words): try to.encode("p", forKey: .b); try to.encode(words, forKey: .i)
        case .heading(let level, let words): try to.encode("h", forKey: .b); try to.encode(level, forKey: .n); try to.encode(words, forKey: .i)
        case .rule: try to.encode("hr", forKey: .b)
        case .quote(let blocks): try to.encode("q", forKey: .b); try to.encode(blocks, forKey: .c)
        case .list(let first, let items):
            try to.encode("l", forKey: .b)
            try to.encodeIfPresent(first, forKey: .n)
            try to.encode(items, forKey: .items)
        case .table(let table): try to.encode("t", forKey: .b); try table.encode(to: encoder)
        case .code(let code): try to.encode("c", forKey: .b); try code.encode(to: encoder)
        case .math(let tex): try to.encode("m", forKey: .b); try to.encode(tex, forKey: .tex)
        case .pictures(let items, let compare):
            try to.encode("i", forKey: .b)
            try to.encode(items, forKey: .items)
            if compare { try to.encode(true, forKey: .compare) }
        case .notes(let items): try to.encode("f", forKey: .b); try to.encode(items, forKey: .items)
        case .typed(let words): try to.encode("w", forKey: .b); try to.encode(words, forKey: .i)
        case .strip(let band): try to.encode("strip", forKey: .b); try band.encode(to: encoder)
        case .hits(let hits): try to.encode("hits", forKey: .b); try hits.encode(to: encoder)
        case .peek(let peek): try to.encode("peek", forKey: .b); try peek.encode(to: encoder)
        case .paste(let text, let from):
            try to.encode("paste", forKey: .b)
            try to.encodeIfPresent(from, forKey: .label)
            try to.encode(text, forKey: .t)
        }
    }
}
