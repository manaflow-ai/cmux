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
}

public struct PageNote: Codable, Equatable, Sendable {
    public var n: Int?
    public var i: PageWords
}

/// A picture or a clip. The app loads it by `src`, as the page asks its host to.
public struct PagePicture: Codable, Equatable, Sendable {
    public var src: String, alt: String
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
    var isEmpty: Bool { spans.allSatisfy { $0.t.isEmpty && $0.pic == nil } }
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
    private enum Key: String, CodingKey { case t, l, f, href, chip, icon, after, path, press, title, copy, tex, block, claim, at, pic }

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
    }
}

extension PageBlock: Codable {
    private enum Key: String, CodingKey { case b, i, n, c, items, tex, compare }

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
        }
    }
}
