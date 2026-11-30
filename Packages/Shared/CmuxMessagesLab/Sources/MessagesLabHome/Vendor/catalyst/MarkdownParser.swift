import Foundation

// Markdown for message bubbles (shared/MARKDOWN.md). CommonMark block and inline
// structure plus the GFM extensions (tables, task lists, strikethrough, extended
// autolinks), written for chat:
// - A newline inside a paragraph is a line break (chat text keeps its lines).
// - Raw HTML is never interpreted: tags are literal text. Images are never
//   loaded: `![alt](src)` is the text "[Image: alt]", a link when its URL is
//   allowed; only a host's MarkdownImageProvider shows one.
// - Message text is untrusted: a link is a link only when MarkdownLinkPolicy
//   allows its URL (http, https, mailto and the host's extra schemes).
// - Table rows keep cells beyond the header's count (GFM drops them); a pipe in
//   a code span does not split a cell.
// The parser is pure (Foundation only, no UIKit), thread safe and runs off main.
// Top-level blocks carry their source line range, so a stream re-parses only
// from the start of its last top-level block (MarkdownStore).

/// Inline styles of a run of display text.
struct MDStyle: OptionSet, Hashable {
    let rawValue: UInt16
    static let emphasis = MDStyle(rawValue: 1)
    static let strong = MDStyle(rawValue: 2)
    static let strike = MDStyle(rawValue: 4)
    static let code = MDStyle(rawValue: 8)
    static let link = MDStyle(rawValue: 16)
    static let image = MDStyle(rawValue: 32)
}

/// One styled run: a UTF-16 range of `MDText.string`.
struct MDSpan: Hashable {
    var location: Int
    var length: Int
    var style: MDStyle
    var link: String?
    /// An image's source exactly as written (`![alt](src)`), for the host's
    /// MarkdownImageProvider only. The engine never loads it.
    var image: String? = nil
}

// MARK: - Link policy

/// Which URLs markdown may turn into clickable links (shared/MARKDOWN.md, Security).
/// Message text is untrusted (agent output): only http, https, mailto and the schemes in
/// `extraSchemes` become links. Everything else stays plain text: javascript:, vbscript:,
/// file:, data:, blob:, ftp:, app schemes, relative URLs, URLs without a scheme, and URLs
/// with control characters or an obfuscated scheme ("java&#x09;script:", "%6Aavascript:").
/// The parser applies it to every link it makes; the hosts check it again at click time.
enum MarkdownLinkPolicy {
    static let builtInSchemes: Set<String> = ["http", "https", "mailto"]
    private static let lock = NSLock()
    private static var extra: Set<String> = []
    /// Extra schemes the host app allows (lowercase, without ":"; empty by default). Set it at
    /// launch, before the first message is parsed: parsed documents and layouts are cached.
    static var extraSchemes: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return extra }
        set { lock.lock(); extra = Set(newValue.map { $0.lowercased() }); lock.unlock() }
    }
    // cmux: one exact link form of a scheme that is not allowed whole (Home's Chief subagent
    // links, `URL.isChiefSubagentLink`): a URL of another scheme is a link only when this rule allows it.
    // Set at launch with `extraSchemes`; nil allows nothing more.
    private static var rule: (@Sendable (URL) -> Bool)?
    static var extraRule: (@Sendable (URL) -> Bool)? {
        get { lock.lock(); defer { lock.unlock() }; return rule }
        set { lock.lock(); rule = newValue; lock.unlock() }
    }

    /// The URL string to use for a link destination, or nil (not a link). Leading and trailing
    /// whitespace and control characters are removed first; the scheme is compared without case.
    static func sanitize(_ raw: String) -> String? {
        func edge(_ u: Unicode.Scalar) -> Bool {
            switch u.properties.generalCategory {
            case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
            default: return u.properties.isWhitespace
            }
        }
        var u = Array(raw.unicodeScalars)
        while let f = u.first, edge(f) { u.removeFirst() }
        while let l = u.last, edge(l) { u.removeLast() }
        // Embedded control, format (zero-width, bidi), NUL or whitespace: never a link.
        guard !u.isEmpty, u.count <= 8192, !u.contains(where: edge) else { return nil }
        // RFC 3986 scheme: ASCII letter, then letters, digits, "+", "-", "." up to the first ":".
        // "&" (an entity), "%" (percent-encoding), "/" (relative) or anything else before the
        // colon means no scheme: not a link.
        guard let colon = u.firstIndex(of: ":"), colon > 0 else { return nil }
        let head = u.prefix(upTo: colon) // no range subscript
        func ascii(_ c: Unicode.Scalar) -> Bool { c.isASCII && (("a"..."z").contains(c) || ("A"..."Z").contains(c)) }
        guard let first = head.first, ascii(first),
              head.allSatisfy({ ascii($0) || ($0.isASCII && ("0"..."9").contains($0)) || $0 == "+" || $0 == "-" || $0 == "." }) else { return nil }
        let scheme = String(String.UnicodeScalarView(head)).lowercased()
        let whole = builtInSchemes.contains(scheme) || extraSchemes.contains(scheme)
        guard whole || extraRule != nil else { return nil }
        let s = String(String.UnicodeScalarView(u))
        guard let url = URL(string: s), url.scheme?.lowercased() == scheme else { return nil }
        if !whole { return extraRule?(url) == true ? s : nil } // cmux: one exact form
        let rest = u.count - colon - 1
        switch scheme {
        case "http", "https": guard let h = url.host, !h.isEmpty else { return nil }
        default: guard rest > 0 else { return nil }
        }
        return s
    }

    /// The click-time check (defence in depth): the hosts open only URLs this allows.
    static func allows(_ url: URL) -> Bool { sanitize(url.absoluteString) != nil }
    static func allows(_ s: String) -> Bool { sanitize(s) != nil }

    /// "[Image: alt]" (or "[Image]"): the text of every image (a link when its URL is allowed).
    static func imagePlaceholder(_ alt: String) -> String {
        alt.isEmpty ? MessagesLabLocalization.string("markdown.image.placeholderEmpty", "[Image]")
            : String(format: MessagesLabLocalization.string("markdown.image.placeholder", "[Image: %@]"), alt)
    }
}

/// Inline content, flattened: the display string and its styled runs.
/// Line breaks are "\n" in the string.
struct MDText: Hashable {
    var string: String = ""
    var spans: [MDSpan] = []
    var isEmpty: Bool { string.isEmpty }
}

enum MDAlign: Hashable { case none, left, center, right }

struct MDTable: Hashable {
    var aligns: [MDAlign]
    var header: [MDText]
    var rows: [[MDText]]
    var columns: Int { aligns.count }
}

struct MDItem: Hashable {
    /// The marker as written: "-", "*", "+", "3.", "4)".
    var marker: String
    /// nil: not a task; false: "[ ]"; true: "[x]".
    var task: Bool?
    var blocks: [MDBlock]
}

struct MDList: Hashable {
    var ordered: Bool
    var start: Int
    /// Loose: a blank line between items or inside an item.
    var loose: Bool
    var items: [MDItem]
}

struct MDBlock: Hashable {
    indirect enum Kind: Hashable {
        case paragraph(MDText)
        case heading(level: Int, MDText)
        /// `closed` is false for a fence that runs to the end of the text (a stream).
        case code(lang: String, text: String, fenced: Bool, closed: Bool)
        case quote([MDBlock])
        case list(MDList)
        case table(MDTable)
        case rule
    }
    var kind: Kind
    /// Rendering differs from the plain text path (MDDocument.isRich).
    var rich = true
    /// A blank line separates this block from the one before it (same container).
    var blankBefore: Bool = false
    /// Source lines [lower, upper) (top-level blocks only; 0..<0 inside containers).
    var lines: Range<Int> = 0..<0
}

struct MDDocument: Hashable {
    var blocks: [MDBlock]
    /// Whether rendering differs from plain text: any block other than a plain
    /// paragraph, or any styled run other than an autolink. Plain documents keep the
    /// plain text path (same pixels as before markdown existed).
    var isRich: Bool
}

enum Markdown {
    /// Off for one run with `--no-markdown` (A/B and the diff harness's plain baseline).
    static var enabled = !ProcessInfo.processInfo.arguments.contains("--no-markdown")

    /// Cheap pre-check (no allocation): could this text contain markdown syntax?
    /// False means the plain path for sure. cmux: Rust (cmux-chat-markdown), through `MarkdownBridge`.
    static func mightContain(_ text: String) -> Bool { MarkdownBridge.mightContain(text) }

    /// Parse a whole text. cmux: the parser is Rust (cmux-chat-markdown), through `MarkdownBridge`.
    static func parse(_ text: String) -> MDDocument { MarkdownBridge.document(text) }
}
