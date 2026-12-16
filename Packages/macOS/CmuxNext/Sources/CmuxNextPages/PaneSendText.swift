public import CmuxNextSettings
import Foundation

/// A Send to a terminal or Chief as text (the viewers' send dock and the browser's annotate dock): each
/// field on one line with no control characters, and a terminal's whole text as one line.
public struct PaneSendText {
    public init() {}
    /// The longest line a terminal gets.
    public nonisolated static let maximumTerminalLine = 16 * 1024

    /// `text` on one line with no control characters (page text cannot end a terminal's paste), cut at 2000.
    public static func oneLine(_ text: String) -> String {
        String(noControls(text).prefix(2000))
    }

    /// `text`'s lines as one line, joined by " · ", with no control characters: a new line pasted into a
    /// program that did not ask for bracketed paste runs what is before it, and the app cannot read that
    /// mode (cmux-window-rules `tabs_draft.rs`), so a terminal never gets one.
    public nonisolated static func terminalLine(_ text: String) -> String {
        let parts = text.split(whereSeparator: \.isNewline).map { noControls(String($0)).trimmingCharacters(in: .whitespaces) }
        return String(parts.filter { !$0.isEmpty }.joined(separator: " · ").prefix(maximumTerminalLine))
    }

    /// A viewer's annotations as text: per annotation its number, comment, quote and place (its own
    /// file's path and lines: a diff's annotations span files). Every field is one line.
    public static func annotations(_ annotations: [JSONValue]) -> String {
        var lines = ["Annotations:"]
        for (index, annotation) in annotations.enumerated() {
            let quote = oneLine(annotation["text"]?.stringValue ?? "")
            let comment = oneLine(annotation["annotation"]?.stringValue ?? "")
            let number = annotation["number"]?.intValue ?? index + 1
            lines.append("\(number). " + (comment.isEmpty ? "\u{201C}\(quote)\u{201D}" : comment))
            if !comment.isEmpty, !quote.isEmpty { lines.append("   \u{201C}\(quote)\u{201D}") }
            let place = annotation["where"]
            let path = oneLine(place?["path"]?.stringValue ?? "")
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

    /// `body` as sorted-key JSON text (the send dock's target list: a handful of rows), encoded outside main-actor code.
    public nonisolated static func json(_ body: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func noControls(_ text: String) -> String {
        text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
    }
}
