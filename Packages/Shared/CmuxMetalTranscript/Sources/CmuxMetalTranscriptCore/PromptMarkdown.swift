import Foundation

/// Whether a sent prompt is written in Markdown, as the web pane decides it (webviews `promptMarkdown.ts`
/// `isPromptMarkdown`, PromptText.tsx `PromptTyped`): block syntax at a line start, paired inline syntax, or a pipe
/// table. Anything else is drawn as the literal text the person typed, line breaks kept, and so is a prompt over
/// `hugeCharacters` (promptCollapse.ts `HUGE_PROMPT_CHARS`). The patterns are the web pane's, unchanged.
public enum PromptMarkdown {
    /// promptCollapse.ts `HUGE_PROMPT_CHARS` (JavaScript string length, UTF-16).
    public static let hugeCharacters = 200_000

    private static let block = regex(#"(?:^|\n)(?:[ \t]*(?:>(?:[ \t]|$)|[-*+][ \t]+\S|\d+[.)][ \t]+\S|```)|#{1,6}[ \t]+\S)"#)
    private static let inline = regex(#"`[^`\n]+`|\*\*[^*\s](?:[^*\n]*[^*\s])?\*\*|!?\[[^\[\]\n]+\]\((?:[^()\s]|\([^()\s]*\))+\)|!\[\]\((?:[^()\s]|\([^()\s]*\))+\)"#)
    private static let separator = regex(#"^[ \t]*(?:\|[ \t]*)?:?-{2,}:?[ \t]*(?:\|[ \t]*:?-{2,}:?[ \t]*)*(?:\|[ \t]*)?$"#)

    private static func regex(_ pattern: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: pattern) }

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        regex?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// True when the prompt's text renders as Markdown in the web pane's bubble.
    public static func isMarkdown(_ bytes: [UInt8]) -> Bool {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.utf16.count > hugeCharacters { return false }
        if text.contains("\r") { text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
        if matches(block, text) || matches(inline, text) { return true }
        return hasTable(text)
    }

    /// A row holding a `|`, then a separator row holding one (promptMarkdown.ts `hasTable`).
    private static func hasTable(_ text: String) -> Bool {
        guard text.contains("|"), text.contains("--") else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for i in lines.indices.dropFirst() where lines[i].contains("|") && lines[i - 1].contains("|") {
            if matches(separator, lines[i]) { return true }
        }
        return false
    }
}
