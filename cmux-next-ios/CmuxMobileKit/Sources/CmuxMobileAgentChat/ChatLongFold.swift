import CmuxMobileDesign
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
    static var previewLines: Int { CmuxMobileChatPresentation.standard.messagePreviewVisibleLines }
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

    /// A notice folds to its one line (`NoticeFoldLine`) once it takes more than one line, however short:
    /// acpmux's bookkeeping is not worth half a screen (Aziz, 2026-12-16, a 600-byte "Background command
    /// finished …" drawn as a full card). One line on an iPhone SE, the narrowest phone the app runs on: 375 pt
    /// less the transcript's and the card's sides leave about 315 pt, and body text at the default size
    /// averages about 7 pt a character, so about 44 characters.
    static let noticeLineCharacters = 44

    /// Whether a notice's `text` folds to its line: more than one line, or longer than one line on an
    /// iPhone SE. Only for a notice; any other long body folds by `folds`, and an agent's own message never.
    static func foldsNotice(_ text: String) -> Bool {
        if text.utf8.count > foldBytes { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains(where: \.isNewline) || trimmed.count > noticeLineCharacters
    }

    /// Whether `incoming`'s row folds to a notice's line in the transcript: the one predicate the card
    /// (`AgentIncomingCard`) and the bench (`ChatScrollBench.isLongBody`) both read, so a row is never
    /// measured at one height and drawn at another. One notice only: a stack of messages, or an agent's
    /// own message however long, never folds.
    static func foldsLine(_ incoming: AgentIncoming) -> Bool {
        incoming.isNotice && incoming.messages.count == 1 && foldsNotice(incoming.messages[0].text)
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
        /// The preview ends in a whole code block (a command's first lines of output): no fade over it.
        var endsInCode = false
        /// `restLines` counts lines the reader sees as lines (output), not a paragraph's source lines.
        var countsLines = false
        var isWhole: Bool { restBytes == 0 }
    }

    /// A preview's head before a command's output: at most this many bytes (about three lines on an
    /// iPhone SE; 300 drew 7 to 9, verifier 002).
    static let headBytes = 130
    /// The output lines a preview shows.
    static let outputLines = 4

    /// The folded preview of a body whose output is a code block (an acpmux notice): its head, cut to
    /// about three lines, then the output's first lines as a whole code block. Nil for any other body.
    static func outputPreview(_ text: String) -> Shown? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let open = lines.firstIndex(where: { fenceMark($0) != nil }), let mark = fenceMark(lines[open]),
              lines[..<open].reduce(0, { $0 + $1.utf8.count + 1 }) < 2_000 else { return nil }
        let close = lines[(open + 1)...].firstIndex { $0.drop { $0 == " " }.hasPrefix(mark) } ?? lines.endIndex
        let output = lines[(open + 1)..<close]
        guard output.count > outputLines || close < lines.endIndex - 1 else { return nil }
        var head = lines[..<open].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if head.utf8.count > headBytes {
            var end = head.utf8.index(head.utf8.startIndex, offsetBy: headBytes)
            while end > head.startIndex, String.Index(end, within: head) == nil { end = head.utf8.index(before: end) }
            var cut = head[..<end]
            if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) < 40 { cut = cut[..<space] }
            head = cut.trimmingCharacters(in: .whitespaces) + "…"
        }
        let shownOutput = output.prefix(outputLines)
        let preview = (head.isEmpty ? "" : head + "\n\n") + lines[open] + "\n" + shownOutput.joined(separator: "\n") + "\n" + mark
        let hiddenOutput = output.count - shownOutput.count
        let after = close < lines.endIndex ? lines[(close + 1)...].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count : 0
        let restBytes = max(text.utf8.count - preview.utf8.count, 1)
        return Shown(text: preview, restBytes: restBytes, restLines: hiddenOutput + after, endsInCode: true, countsLines: hiddenOutput > 0)
    }

    /// The backticks or tildes that open a fenced block on `line`, nil when it opens none.
    private static func fenceMark(_ line: Substring) -> String? {
        let trimmed = line.drop { $0 == " " }
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let mark = trimmed.prefix { $0 == first }
        return mark.count >= 3 ? String(mark) : nil
    }

    /// The body shown at `level` (0: the preview).
    static func shown(_ text: String, level: Int) -> Shown {
        if level == 0, let preview = outputPreview(text) { return preview }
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
        // Lines the reader sees as lines: the rest's non-empty lines, fences left out.
        let restLines = rest.split(separator: "\n").filter { fenceMark($0) == nil && !$0.allSatisfy(\.isWhitespace) }.count
        let inCode = fences(shown) > 0
        return Shown(text: shown, restBytes: rest.utf8.count, restLines: max(restLines, 1), countsLines: inCode)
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

    /// A folded notice's one line, as CLIs and agent apps draw a command's output (Aziz, 2026-12-15: "the most
    /// minimal presentation, like the CLI and apps do"): its title without the `[notice from …]` head or the
    /// output, how many lines it holds, and whether a nonzero exit failed it.
    struct Summary: Equatable {
        var title: String
        var lines: Int
        var failed: Bool
    }

    static func summary(_ text: String) -> Summary {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        let first = all.first { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? ""
        var title = first.replacingOccurrences(of: "**", with: "")
        if let head = title.range(of: #"^\[notice from [^\]]{1,80}\][ \t]*"#, options: .regularExpression) { title.removeSubrange(head) }
        if let output = title.range(of: #"[ \t]*Last \d+ lines? of (?:its|the) output:.*$"#, options: .regularExpression) {
            title.removeSubrange(output)
        }
        title = title.trimmingCharacters(in: .whitespaces)
        if title.isEmpty { title = "Notice" }
        let lines = all.filter { fenceMark($0) == nil && !$0.allSatisfy(\.isWhitespace) }.count
        let exit = text.firstMatch(of: #/\(exit (-?\d+)[;)]/#).flatMap { Int($0.1) }
        return Summary(title: title, lines: max(lines, 1), failed: exit.map { $0 != 0 } ?? false)
    }

    /// The Show more row's words: "Show more", and how much is left ("1,240 more lines").
    static func moreLabel(_ shown: Shown) -> String { "Show more" }

    static func moreDetail(_ shown: Shown) -> String? {
        guard shown.countsLines, shown.restLines > 1 else { return nil }
        return "\(shown.restLines.formatted()) more lines"
    }
}
