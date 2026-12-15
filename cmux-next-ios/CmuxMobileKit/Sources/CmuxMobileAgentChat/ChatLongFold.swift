import Foundation

/// A long message body in the transcript opens folded: its first lines, the last of them fading, and a
/// Show more row under them (acpmux's "[notice from acpmux] Background command finished …" with tens of
/// kilobytes of command output, another agent's long report; Aziz, 2026-12-14: "collapse/truncate insanely
/// long chat items … behind a tidy Show more, with no layout jump when expanding").
///
/// Folded, only the preview is laid out: a card of 90 KB costs what a card of ten lines does, on open, on
/// scroll and when its height is measured. Show more opens it a chunk at a time (`chunkBytes` each): one tap
/// never lays out more than a chunk on the main thread, so no tap stalls a frame, however long the body.
/// Show less folds it again.
///
/// The state is the transcript's disclosures (`ChatDisclosures`), keyed by the row: `key(rowID:)` is open
/// (the first chunk), `chunkKey(rowID:_:)` each chunk after it. A reused cell and the list's height cache
/// (`ChatRowLookup.fold`) both read it, so a row measured folded is never drawn open, and the tapped row's
/// top holds while it opens (`toggleDisclosure`, the transcript's fold hold).
enum ChatLongFold {
    /// A body folds past this many bytes or lines.
    static let foldBytes = 1_400
    static let foldLines = 16
    /// The preview: at most this many lines and bytes of the head.
    static let previewLines = 10
    static let previewBytes = 900
    /// Each Show more opens about this much more.
    static let chunkBytes = 8_000

    static func key(rowID: String) -> String { "code-\(rowID)" }
    static func chunkKey(rowID: String, _ chunk: Int) -> String { "code-\(rowID)+\(chunk)" }

    /// Whether `text` is long enough to fold.
    static func folds(_ text: String) -> Bool {
        let utf8 = text.utf8
        if utf8.count > foldBytes { return true }
        var lines = 1
        for byte in utf8 where byte == 0x0A {
            lines += 1
            if lines > foldLines { return true }
        }
        return false
    }

    /// How much of the body is open: 0 folded, 1 the first chunk, n the first n chunks.
    @MainActor static func level(rowID: String, in disclosures: ChatDisclosures?) -> Int {
        guard let disclosures, disclosures.isOpen(key(rowID: rowID)) == true else { return 0 }
        var level = 1
        while disclosures.isOpen(chunkKey(rowID: rowID, level)) == true { level += 1 }
        return level
    }

    /// What a body shows at `level`: its head cut at a line or a space, and what is left after it.
    struct Shown: Equatable {
        var text: String
        /// Bytes and lines left after `text` (0 when it is the whole body).
        var restBytes: Int
        var restLines: Int
        var isWhole: Bool { restBytes == 0 }
    }

    /// The body shown at `level` (0: the preview).
    static func shown(_ text: String, level: Int) -> Shown {
        let utf8 = text.utf8
        let limit = level == 0 ? previewBytes : level * chunkBytes
        let lineLimit = level == 0 ? previewLines : Int.max
        var lines = 0
        var cut: String.Index?
        var index = utf8.startIndex
        var count = 0
        while index != utf8.endIndex {
            if utf8[index] == 0x0A {
                lines += 1
                if lines >= lineLimit { cut = index; break }
            }
            count += 1
            if count >= limit {
                cut = index
                break
            }
            index = utf8.index(after: index)
        }
        guard var end = cut else { return Shown(text: text, restBytes: 0, restLines: 0) }
        // Back to the last line break (or space) before the cut, unless that loses most of the chunk.
        let floor = utf8.index(end, offsetBy: -min(utf8.distance(from: utf8.startIndex, to: end), limit / 3))
        var back = end
        while back > floor, utf8[back] != 0x0A, utf8[back] != 0x20 { back = utf8.index(before: back) }
        if back > floor { end = back }
        // Never inside a character.
        while end > text.startIndex, String.Index(end, within: text) == nil { end = utf8.index(before: end) }
        var shown = String(text[..<end])
        while shown.last?.isWhitespace == true { shown.removeLast() }
        // A code fence opened in the shown part is closed there, so the rest never draws as code.
        if fences(shown) % 2 == 1 { shown += "\n```" }
        let rest = text[end...]
        var restLines = 0
        for byte in rest.utf8 where byte == 0x0A { restLines += 1 }
        return Shown(text: shown, restBytes: rest.utf8.count, restLines: max(restLines, 1))
    }

    /// Lines that open or close a code fence.
    private static func fences(_ text: String) -> Int {
        var count = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { count += 1 }
        }
        return count
    }

    /// The Show more row's words: "Show more", and how much is left ("1,240 more lines").
    static func moreLabel(_ shown: Shown) -> String { "Show more" }

    static func moreDetail(_ shown: Shown) -> String? {
        guard shown.restLines > 1 else { return nil }
        return "\(shown.restLines.formatted()) more lines"
    }
}
