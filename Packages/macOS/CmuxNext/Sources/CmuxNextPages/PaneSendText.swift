public import CmuxNextSettings
import Foundation

/// A Send to a terminal or Chief as text (the viewers' send dock and the browser's annotate dock): each
/// field on one line with no control characters, and a terminal's whole text as one line.
public extension String {
    /// The longest line a terminal gets.
    static let paneSendMaximumTerminalLine = 16 * 1024

    /// This text on one line with no control characters (page text cannot end a terminal's paste), cut at 2000.
    var paneSendOneLine: String {
        String(withoutControls.prefix(2000))
    }

    /// This text's lines as one line, joined by " · ", with no control characters: a new line pasted into a
    /// program that did not ask for bracketed paste runs what is before it, and the app cannot read that
    /// mode (cmux-window-rules `tabs_draft.rs`), so a terminal never gets one.
    var paneSendTerminalLine: String {
        let parts = split(whereSeparator: \.isNewline).map { String($0).withoutControls.trimmingCharacters(in: .whitespaces) }
        return String(parts.filter { !$0.isEmpty }.joined(separator: " · ").prefix(Self.paneSendMaximumTerminalLine))
    }

    private var withoutControls: String {
        unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
    }
}

public extension Array where Element == JSONValue {
    /// A viewer's annotations as text: per annotation its number, comment, quote and place (its own
    /// file's path and lines: a diff's annotations span files). Every field is one line.
    var paneSendAnnotations: String {
        var lines = ["Annotations:"]
        for (index, annotation) in enumerated() {
            let quote = (annotation["text"]?.stringValue ?? "").paneSendOneLine
            let comment = (annotation["annotation"]?.stringValue ?? "").paneSendOneLine
            let number = annotation["number"]?.intValue ?? index + 1
            lines.append("\(number). " + (comment.isEmpty ? "\u{201C}\(quote)\u{201D}" : comment))
            if !comment.isEmpty, !quote.isEmpty { lines.append("   \u{201C}\(quote)\u{201D}") }
            let place = annotation["where"]
            let path = (place?["path"]?.stringValue ?? "").paneSendOneLine
            guard !path.isEmpty else { continue }
            if let start = place?["startLine"]?.intValue {
                let end = place?["endLine"]?.intValue ?? start
                lines.append("   " + path + ":" + (end > start ? "\(start)-\(end)" : "\(start)"))
            } else {
                lines.append("   " + path)
            }
        }
        return lines.joined(separator: "\n")
    }
}
