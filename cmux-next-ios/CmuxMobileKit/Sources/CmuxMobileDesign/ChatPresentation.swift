#if os(iOS)
import CoreGraphics
import Foundation

/// Presentation metrics shared by every acpmux chat row.
///
/// The Mac transcript keeps prose at 14px, activity rows at 13px, a 32px row
/// pitch, and an eight-line preview cap. Keeping those decisions in one model
/// prevents the SwiftUI and UIKit paths from drifting as new row kinds land.
public struct CmuxMobileChatPresentation: Sendable, Equatable {
    public var proseFontSize: CGFloat = 14
    public var proseLineHeight: CGFloat = 20
    public var activityFontSize: CGFloat = 13
    public var activityLineHeight: CGFloat = 20
    public var codeFontSize: CGFloat = 13
    public var rowPitch: CGFloat = 32
    public var iconSlot: CGFloat = 16
    public var iconGap: CGFloat = 8
    public var userBubblePaddingVertical: CGFloat = 9
    public var userBubblePaddingHorizontal: CGFloat = 12
    public var userBubbleRadius: CGFloat = 16
    public var cardRadius: CGFloat = 16
    public var toolOutputVisibleLines: Int = 8
    public var toolOutputLineHeight: CGFloat = 19
    public var messagePreviewVisibleLines: Int = 8

    public init() {}

    public static let standard = Self()

    /// The text on a folded thought row. This follows the Mac's `thoughtHead` model by using a
    /// leading heading or bold title as the line, then removing summarized-thinking narration and
    /// Markdown decoration so the preview reads as prose.
    public static func thoughtPreview(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var index = 0
        while index < lines.count && lines[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            index += 1
        }
        guard index < lines.count else { return "Thought" }

        let first = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
        if let heading = capture(first, pattern: #"^\s*#{1,6}\s+(.+?)\s*#*\s*$"#) {
            return thoughtLine(heading)
        }
        if let heading = capture(first, pattern: #"^\s*\*\*([^*]+?)\*\*\s*$"#) {
            return thoughtLine(heading)
        }
        if let heading = capture(first, pattern: #"^\s*\*\*([^*]+?)(?::\*\*\s+|\*\*\s*[:—–-]\s+).*$"#) {
            return thoughtLine(heading)
        }

        return thoughtLine(first)
    }

    /// The portion revealed under a folded thought's line. The Mac leaves the preview in place
    /// while opening, so the first line is removed from the body. A bold lead-in contributes its
    /// inline prose to the body, preserving the paragraph break that followed the title.
    public static func thoughtBody(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var index = 0
        while index < lines.count && lines[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            index += 1
        }
        guard index < lines.count else { return "" }

        let first = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
        var rest = lines.dropFirst(index + 1).joined(separator: "\n")
            .replacingOccurrences(of: #"^\s*\n"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let inline = capture(first, pattern: #"^\s*\*\*([^*]+?)(?::\*\*\s+|\*\*\s*[:—–-]\s+)(.+)$"#, group: 2) {
            let body = cleanMarkdown(inline)
            if !body.isEmpty {
                rest = rest.isEmpty ? body : "\(body)\n\n\(rest)"
            }
        }
        return rest
    }

    /// Whether opening a thought reveals additional text. A one-line thought remains a quiet row
    /// without a disclosure, matching the Mac's whole-line state.
    public static func thoughtOpens(_ text: String) -> Bool {
        !thoughtBody(text).isEmpty
    }

    /// A compact incoming-message preview. It keeps the first non-empty line and removes list,
    /// quote, and inline emphasis markers just as the Mac's collapsed message row does.
    public static func messagePreview(_ text: String) -> String {
        let line = text.components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        return cleanMarkdown(line)
    }

    private static func cleanMarkdown(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"^\s*(?:#{1,6}\s+|>\s?|[-*+]\s+)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[*_`]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func thoughtLine(_ text: String) -> String {
        let line = unmeta(cleanMarkdown(text))
        return line.isEmpty ? "Thought" : line
    }

    private static func unmeta(_ line: String) -> String {
        let lead = #"^(?:(?:now|so|ok(?:ay)?),?\s+)?(?:i['’]?m|i am|i['’]ll|i will|let me|i)\s+(?:now\s+)?(?:check(?:ing|s)?|read(?:ing|s)?|look(?:ing)?\s+(?:at|over)|review(?:ing|s)?|summariz(?:e|ing)|go(?:ing)?\s+(?:through|over)|process(?:ing)?)\s+(?:the\s+|this\s+|my\s+)?(?:next|previous|prior|latest|last|current|new|following|above)?\s*(?:chunk of\s+|block of\s+|piece of\s+|part of\s+)?(?:thinking|thoughts?|reasoning)\b"#
        guard line.range(of: lead, options: [.regularExpression, .caseInsensitive]) != nil else { return line }
        if let quoted = capture(line, pattern: #"\b(?:reads?|says?|is|goes)\s*:?\s*["'‘“](.+?)["'’”]?\s*$"#) {
            return quoted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let quoted = capture(line, pattern: #"\b(?:thinking|thought|reasoning)\s*:\s*["'‘“](.+?)["'’”]?\s*$"#) {
            return quoted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let sentence = line.replacingOccurrences(of: #"^[^.!?:]*[.!?:]\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = sentence.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'‘’“”")))
        return cleaned.isEmpty ? line : cleaned
    }

    private static func capture(_ text: String, pattern: String, group: Int = 1) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: range), match.numberOfRanges > group,
              let captureRange = Range(match.range(at: group), in: text) else { return nil }
        return String(text[captureRange])
    }
}
#endif
