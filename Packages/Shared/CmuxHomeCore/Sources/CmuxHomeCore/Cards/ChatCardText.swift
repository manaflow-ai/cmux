/// A message's text cut at its ```` ```cmux-card ```` fences: the words between them and each fence's card.
///
/// Only a closed fence whose info string is exactly ``ChatCard/fence`` and whose body parses is a card; a
/// refused or unclosed fence stays in the text as written, so a reader sees what the sender wrote.
///
/// ```swift
/// let text = ChatCardText("Look:\n```cmux-card\n{\"card\":\"screen\",\"machine\":\"mini\"}\n```\nThanks")
/// text.segments // [.text("Look:"), .card(.screen(…), raw: "```cmux-card…```"), .text("Thanks")]
/// text.fallback // "Look:\nScreen Sharing: [mini](vnc://mini)\nThanks"
/// ```
public struct ChatCardText: Sendable, Hashable {
    /// A piece of the text.
    public enum Segment: Sendable, Hashable {
        /// Words between cards, without the line breaks that touched a card.
        case text(String)
        /// A card and its fence as written.
        case card(ChatCard, raw: String)
    }

    /// The pieces in order; one `.text` when the text holds no card.
    public let segments: [Segment]

    /// Cuts `text` at its card fences.
    public init(_ text: String) {
        // Cheap out: most messages name no card.
        guard text.contains(ChatCard.fence) else {
            segments = [.text(text)]
            return
        }
        var segments: [Segment] = []
        var pending: [Substring] = []
        func flush() {
            let words = pending.joined(separator: "\n").trimmingCharacters(in: .newlines)
            pending.removeAll()
            if !words.isEmpty { segments.append(.text(words)) }
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard let marker = Self.opening(line) else {
                pending.append(line)
                index += 1
                continue
            }
            // The closing line: the same marker character, at least as long, nothing after it.
            var end = index + 1
            while end < lines.count, !Self.closes(lines[end], marker: marker) { end += 1 }
            guard end < lines.count else {
                pending.append(contentsOf: lines[index...])
                break
            }
            let body = lines[(index + 1)..<end].joined(separator: "\n")
            let raw = lines[index...end].joined(separator: "\n")
            if case .success(let card) = ChatCard.parse(body) {
                flush()
                segments.append(.card(card, raw: raw))
            } else {
                pending.append(contentsOf: lines[index...end])
            }
            index = end + 1
        }
        flush()
        self.segments = segments.isEmpty ? [.text("")] : segments
    }

    /// Whether the text holds at least one card.
    public var hasCards: Bool {
        segments.contains { if case .card = $0 { true } else { false } }
    }

    /// The cards in order.
    public var cards: [ChatCard] {
        segments.compactMap { if case .card(let card, _) = $0 { card } else { nil } }
    }

    /// The text with each card as its ``ChatCard/markdown``: what a client without cards shows.
    public var fallback: String {
        segments.map { segment in
            switch segment {
            case .text(let words): words
            case .card(let card, _): card.markdown
            }
        }.joined(separator: "\n")
    }

    /// The fence marker (three or more backticks or tildes) when `line` opens a card fence, else nil.
    static func opening(_ line: Substring) -> Substring? {
        let trimmed = line.drop { $0 == " " }
        guard line.count - trimmed.count <= 3, let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let marker = trimmed.prefix { $0 == first }
        guard marker.count >= 3 else { return nil }
        let info = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        return info == ChatCard.fence ? marker : nil
    }

    /// Whether `line` closes a fence opened with `marker`.
    static func closes(_ line: Substring, marker: Substring) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = marker.first, trimmed.count >= marker.count else { return false }
        return trimmed.allSatisfy { $0 == first }
    }
}
