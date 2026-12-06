import Foundation

/// cmux: a rich action card in the Home transcript, made from a link in an agent's Markdown
/// (plans/cmux-next/action-cards-DESIGN.md). One model and one renderer
/// (``HomeActionCardRowProvider``) for every card kind; a kind only adds a recognizer that turns
/// its link into a card (``HomeActionCards/card(label:url:)``) and a client that keeps the card's
/// state live. The fields follow the Chief widgets schema (title, subtitle, symbol, one primary
/// action, progress), so a card can later come from a Chief widget as well as from a link.
struct HomeActionCard: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// A cmux dev build: `http://127.0.0.1:17320/<tag>` (the cmux hq tag opener).
        case devBuild
    }

    var kind: Kind
    /// The thing the card acts on (a dev build's tag); one live state per (kind, id).
    var id: String
    /// The link the card came from (copy and VoiceOver read it; an old opener opens it).
    var url: String
    /// The link's words, without a leading play mark ("Open dev build").
    var label: String
    /// The pull request a dev build tag names (`pr-<N>-<sha>`), if any.
    var pullRequest: Int?
    var state: HomeActionCardState = .init()
    var style: HomeActionCardStyle = .card
}

/// What the card shows now. The renderer reads only this, never the network.
struct HomeActionCardState: Codable, Hashable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// Not known yet (no event from the opener).
        case unknown
        /// Not on this Mac: a click downloads it, then opens it.
        case absent
        /// On this Mac, not opened from this card yet.
        case installed
        case checking, downloading, preparing
        /// The fleet still builds it (or is publishing it).
        case fleet
        /// A click went out; the app opens next.
        case opening
        /// Opened. A click brings the running app to the front.
        case ready
        case failed
    }

    var phase: Phase = .unknown
    /// Whole percent while downloading or preparing.
    var percent: Int?
    /// Bytes of the download, for "129 of 349 MB".
    var receivedBytes: Int64?
    var totalBytes: Int64?
    /// Why it failed, in the opener's words.
    var detail: String?

    var isBusy: Bool { [.checking, .downloading, .preparing, .fleet, .opening].contains(phase) }
}

/// The two looks of a card (the gallery shows both; ``HomeActionCards/style`` picks one).
enum HomeActionCardStyle: String, Codable, CaseIterable, Sendable {
    /// A glass card: glyph, title, the tag and state, and a glass button whose fill is the progress.
    case card
    /// One wide glass button: its whole fill is the progress, the tag small at its end.
    case button
}

enum HomeActionCards {
    /// The look Home draws. Default: ``HomeActionCardStyle/card`` (it names the tag, the pull request and
    /// the state; the button alone hides the tag at narrow widths). The gallery shows both.
    static let style: HomeActionCardStyle = .card

    static let openerHost = "127.0.0.1"
    static let openerPort = 17320

    /// The opener's root URL.
    static var openerBase: URL {
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = openerHost
        parts.port = openerPort
        return parts.url ?? URL(fileURLWithPath: "/")
    }
    private static let tagCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    /// The card a link makes, or nil when no kind takes it.
    static func card(label: String, url: String) -> HomeActionCard? {
        guard let tag = devBuildTag(url) else { return nil }
        var words = label.trimmingCharacters(in: .whitespaces)
        for mark in ["\u{25B6}\u{FE0F}", "\u{25B6}", "\u{25BA}"] where words.hasPrefix(mark) {
            words = String(words.dropFirst(mark.count)).trimmingCharacters(in: .whitespaces)
        }
        return HomeActionCard(kind: .devBuild, id: tag, url: url, label: words, pullRequest: pullRequest(tag), style: style)
    }

    /// The tag of a tag opener link (`http://127.0.0.1:17320/<tag>`, `localhost`, or `/open/<tag>`).
    static func devBuildTag(_ raw: String) -> String? {
        guard let parts = URLComponents(string: raw), parts.scheme == "http",
              parts.host == openerHost || parts.host == "localhost", parts.port == openerPort,
              (parts.query ?? "").isEmpty, parts.fragment == nil else { return nil }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let tag: String
        if path.count == 1, let only = path.first {
            tag = only
        } else if path.count == 2, path.first == "open", let last = path.last {
            tag = last
        } else {
            return nil
        }
        guard (1...64).contains(tag.count), !tag.hasPrefix("_"), !["healthz", "tags"].contains(tag),
              tag.unicodeScalars.allSatisfy(tagCharacters.contains),
              tag.first.map({ $0.isLetter || $0.isNumber }) == true else { return nil }
        return tag
    }

    /// `pr-74371-0ff6350e` -> 74371.
    static func pullRequest(_ tag: String) -> Int? {
        let parts = tag.split(separator: "-")
        guard parts.first == "pr", let second = parts.dropFirst().first, let number = Int(second), number > 0 else { return nil }
        return number
    }

    // MARK: Markdown

    /// `text` cut at its lines that hold only an action card link (a Markdown link, maybe in a
    /// heading, bold, or after a list mark): each is a card in its place, the text before and after
    /// by `textParts`. nil when no line does, or the text holds a code fence (it then maps as it
    /// always did). A link inside a sentence stays a link; its click still opens the build
    /// without a browser (ChatController+ActionCards).
    static func parts(_ text: String, _ textParts: (String) -> [Part]) -> [Part]? {
        guard text.contains(":\(openerPort)/"), !text.contains("```"), !text.contains("~~~"),
              HomeActionCardRowProvider.installed else { return nil }
        var out: [Part] = []
        var pending: [Substring] = []
        var made = false
        func flush() {
            let piece = pending.joined(separator: "\n").trimmingCharacters(in: .newlines)
            pending = []
            if !piece.trimmingCharacters(in: .whitespaces).isEmpty { out += textParts(piece) }
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let card = cardLine(line), let part = HomeActionCardRowProvider.part(card) else {
                pending.append(line)
                continue
            }
            flush()
            out.append(part)
            made = true
        }
        flush()
        return made ? out : nil
    }

    /// The card a line makes when the line is only one link: `## [▶ Open dev build](URL)`,
    /// `**[label](URL)**`, `- [label](URL)` or `<URL>`.
    static func cardLine(_ line: Substring) -> HomeActionCard? {
        var s = line.trimmingCharacters(in: .whitespaces)
        guard s.count < 400, s.contains(":\(openerPort)/") else { return nil }
        while s.hasPrefix("#") { s.removeFirst() }
        for mark in ["- ", "* ", "+ ", "> "] where s.hasPrefix(mark) { s.removeFirst(mark.count) }
        s = s.trimmingCharacters(in: .whitespaces)
        for wrap in ["**", "__", "*", "_"] where s.hasPrefix(wrap) && s.hasSuffix(wrap) && s.count > 2 * wrap.count {
            s = String(s.dropFirst(wrap.count).dropLast(wrap.count))
            break
        }
        if s.hasPrefix("<"), s.hasSuffix(">") {
            let url = String(s.dropFirst().dropLast())
            return card(label: "", url: url)
        }
        guard s.hasPrefix("["), s.hasSuffix(")"), let close = s.range(of: "](") else { return nil }
        let label = String(s.prefix(upTo: close.lowerBound).dropFirst())
        let url = String(s.suffix(from: close.upperBound).dropLast())
        guard !label.contains("]"), !url.contains(" "), !url.contains("(") else { return nil }
        return card(label: label, url: url)
    }
}
