import CmuxEgress
import Foundation

/// cmux: a video a message names shows as a video (HomeWebVideos), as in the agent pane: a web video it links to
/// (Lawrence, 2026-12-04: "can we handle videos better"), and a video file on this Mac, such as a recording the agent
/// just made (2026-12-05: "like if the agent sends me a video"). A link or path in a sentence stays as written, and its
/// video follows the paragraph; a line that is only the video (a bare address or path, `<…>`, `[name](…)`,
/// `![name](…)` or a `code` span of it) is the video in its place. Anything else in code (a fence, a code span with
/// more in it) stays code.
extension HomeMapping {
    /// `text` cut around the web videos it links to: each piece of text by `textParts`, each video one part
    /// (``HomeWebVideos/attachment(for:)``: its bubble or its card, one part whatever its state; with no `videos`, its
    /// Load Video card). nil when it links to none: the text then maps as it always did.
    static func videoParts(_ text: String, videos: HomeWebVideos?, starts: Bool = true, _ textParts: (String) -> [Part]) -> [Part]? {
        guard mayHoldVideo(text) else { return nil }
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
            // A file a sentence only mentions ("converted `in.mov` to `out.mp4`") shows when it is there; a line that
            // is only the file always does (a card that shows it in Finder until it can play).
            for source in videoLinks(in: trimmed)
            where (HomeWebVideos.localPath(source) == nil || FileManager.default.fileExists(atPath: source)) && seen.insert(source).inserted {
                after.append(source)
            }
        }
        flush()
        show(after)
        return seen.isEmpty ? nil : out
    }

    /// Whether `text` names a video (per streamed token: only its lines that may hold one are read).
    static func mayLinkVideo(_ text: String) -> Bool {
        guard mayHoldVideo(text) else { return false }
        return text.split(separator: "\n").contains { !videoLinks(in: String($0)).isEmpty }
    }

    /// Whether `text` names the video `source` (its rows draw again when that video changes).
    static func namesVideo(_ text: String, _ source: String) -> Bool {
        if text.contains(source) { return true }
        guard mayHoldVideo(text) else { return false }
        return text.split(separator: "\n").contains { videoLinks(in: String($0)).contains(source) }
    }

    /// A cheap first look: `text` holds a web address or a movie's extension.
    private static func mayHoldVideo(_ text: String) -> Bool {
        text.contains("https://") || [".mp4", ".mov", ".m4v"].contains { text.range(of: $0, options: .caseInsensitive) != nil }
    }

    /// The video `candidate` names, as its source: a web video (``WebMedia/kind(of:)``) or a video file on this Mac
    /// that plays with no click (``HomeWebVideos/isLocal(_:)``). `picture`: it was written as a picture
    /// (`![alt](…)`), where a GitHub attachment with no extension is a screenshot, never a video.
    /// A local video's source is its absolute path, so one file however it is spelled (`/tmp/a.mp4`,
    /// `file:///tmp/a.mp4`, `~/…`) is one video.
    static func videoSource(_ candidate: String, picture: Bool = false) -> String? {
        if HomeWebVideos.isLocal(candidate) { return HomeWebVideos.localPath(candidate) }
        guard WebMedia.kind(of: candidate) == .video else { return nil }
        if picture, let url = URL(string: candidate), WebMedia.isAttachment(url) { return nil }
        return candidate
    }

    /// The video a line shows when it is only that video: its address or path, `<…>`, `[name](…)`, `![name](…)` or
    /// `` `…` ``. A path with a space counts only inside one of those marks (a bare line is one token).
    static func soleVideo(_ line: String) -> String? {
        var link = line
        var marked = false
        // One code span or one `<…>` around the whole line: "`a.mov` to `b.mp4`" is two spans, not one path.
        if link.count > 2, link.hasPrefix("`"), link.hasSuffix("`") {
            link = String(link.dropFirst().dropLast())
            guard !link.contains("`") else { return nil }
            marked = true
        }
        if link.hasPrefix("<"), link.hasSuffix(">") {
            link = String(link.dropFirst().dropLast())
            guard !link.contains("<"), !link.contains(">") else { return nil }
            marked = true
        }
        let picture = link.hasPrefix("![")
        if picture { link.removeFirst() }
        if let named = link.wholeMatch(of: #/\[[^\]]*\]\(<?([^()<>]+?)>?\)/#) { link = String(named.1); marked = true }
        link = trimmedLink(link.trimmingCharacters(in: .whitespaces))
        guard marked || !link.contains(where: \.isWhitespace), let source = videoSource(link, picture: picture) else { return nil }
        // A web address never holds a space.
        if source.contains(where: \.isWhitespace), WebMedia.webURL(source) != nil { return nil }
        return source
    }

    /// The videos `line` names, in reading order: links and pictures to one, a `code` span or `<…>` that is only one,
    /// and bare addresses and paths. A code span with anything else in it stays code.
    static func videoLinks(in line: String) -> [String] {
        // Most lines name no video: only a line with a web address or a movie's extension is scanned.
        guard mayHoldVideo(line) else { return [] }
        let marks = #/`([^`]*)`|(!?)\[[^\]]*\]\(<?([^()<>]+?)>?\)|<([^<>]+)>|((?:https://|file://|~/|/)[^\s<>()\[\]"'`]+)/#
        var out: [String] = []
        for match in line.matches(of: marks) {
            let source: String?
            if let code = match.output.1 {
                source = videoSource(String(code).trimmingCharacters(in: .whitespaces))
            } else if let target = match.output.3 {
                source = videoSource(String(target), picture: match.output.2 == "!")
            } else if let angled = match.output.4 {
                source = videoSource(String(angled))
            } else if let bare = match.output.5 {
                // A bare path starts a word: `src/out/clip.mp4` names no `/out/clip.mp4`.
                if let before = line.prefix(upTo: match.range.lowerBound).last, !before.isWhitespace, !"(\"'".contains(before) { continue }
                source = videoSource(trimmedLink(String(bare)))
            } else {
                source = nil
            }
            if let source { out.append(source) }
        }
        return out
    }

    /// A link without the sentence's punctuation after it ("….mp4." is "….mp4").
    private static func trimmedLink(_ link: String) -> String {
        var link = Substring(link)
        while let last = link.last, ".,;:!?*_~'\"".contains(last) { link = link.dropLast() }
        return String(link)
    }
}
