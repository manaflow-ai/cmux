import CmuxEgress
import Foundation

/// cmux: a web video a message links to shows as a video (HomeWebVideos), as in the agent pane (Lawrence, 2026-12-04:
/// "can we handle videos better"). A link in a sentence stays a link, and its video follows the paragraph; a line
/// that is only the link (a bare address, `<address>` or `[name](address)`) is the video in its place. Links in
/// code (a fence or a `code` span) stay code.
extension HomeMapping {
    /// `text` cut around the web videos it links to: each piece of text by `textParts`, each video one part
    /// (``HomeWebVideos/attachment(for:)``: its bubble or its card, one part whatever its state; with no `videos`, its
    /// Load Video card). nil when it links to none: the text then maps as it always did.
    static func videoParts(_ text: String, videos: HomeWebVideos?, starts: Bool = true, _ textParts: (String) -> [Part]) -> [Part]? {
        guard text.contains("https://") else { return nil }
        var out: [Part] = []
        var pending: [Substring] = []
        var after: [String] = []
        var seen: Set<String> = []
        var fence: String?
        func flush() {
            let piece = pending.joined(separator: "\n").trimmingCharacters(in: .newlines)
            pending = []
            if !piece.trimmingCharacters(in: .whitespaces).isEmpty { out += textParts(piece) }
        }
        func show(_ sources: [String]) {
            out += sources.map { .attachment(videos?.attachment(for: $0, starts: starts) ?? HomeWebVideos.attachment(for: $0)) }
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                pending.append(line)
                if trimmed.hasPrefix(open) { fence = nil }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                pending.append(line)
                continue
            }
            if trimmed.isEmpty {
                // The paragraph ends: the videos it links to come here.
                if after.isEmpty { pending.append(line) } else {
                    flush()
                    show(after)
                    after = []
                }
                continue
            }
            if let sole = soleVideo(trimmed), seen.insert(sole).inserted {
                flush()
                show(after)
                after = []
                show([sole])
                continue
            }
            pending.append(line)
            for source in videoLinks(in: trimmed) where seen.insert(source).inserted { after.append(source) }
        }
        flush()
        show(after)
        return seen.isEmpty ? nil : out
    }

    /// Whether `text` links to a web video (per streamed token: only its lines with an address are read).
    static func mayLinkVideo(_ text: String) -> Bool {
        guard text.contains("https://") else { return false }
        return text.split(separator: "\n").contains { $0.contains("https://") && !videoLinks(in: String($0)).isEmpty }
    }

    /// The video a line shows when it is only its link: `address`, `<address>` or `[name](address)`.
    static func soleVideo(_ line: String) -> String? {
        var link = line
        if link.hasPrefix("<"), link.hasSuffix(">") { link = String(link.dropFirst().dropLast()) }
        if link.hasPrefix("!") { return nil } // a picture (`![alt](…)`: GitHub's pasted screenshots) is no video
        if let named = link.wholeMatch(of: #/\[[^\]]*\]\((https://[^\s)]+)\)/#) { link = String(named.1) }
        link = trimmedLink(link)
        guard !link.contains(where: \.isWhitespace), WebMedia.kind(of: link) == .video else { return nil }
        return link
    }

    /// The web videos `line` links to, in order, outside its `code` spans and pictures (`![alt](…)`).
    static func videoLinks(in line: String) -> [String] {
        let prose = line.replacing(#/`[^`]*`/#, with: " ").replacing(#/!\[[^\]]*\]\([^)]*\)/#, with: " ")
        return prose.matches(of: #/https://[^\s<>()\[\]"'`]+/#).compactMap { match in
            let link = trimmedLink(String(match.output))
            return WebMedia.kind(of: link) == .video ? link : nil
        }
    }

    /// A link without the sentence's punctuation after it ("….mp4." is "….mp4").
    private static func trimmedLink(_ link: String) -> String {
        var link = Substring(link)
        while let last = link.last, ".,;:!?*_~'\"".contains(last) { link = link.dropLast() }
        return String(link)
    }
}
