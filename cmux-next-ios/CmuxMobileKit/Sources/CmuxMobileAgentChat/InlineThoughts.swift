import Foundation

/// Reasoning a model wrote into its reply's text rather than the harness's thought channel: Gemini
/// through an OpenAI-compatible endpoint wraps its thought summaries in `<thought>` tags; DeepSeek
/// R1, Qwen, MiniMax, GLM and Kimi write `<think>` blocks; a chat template that opened the block in
/// the prompt leaves only the closing `</think>`. The phone drew those words as the answer, so a
/// finished turn's reply held the model's thinking. Read out of the text (the Mac's rule, acpmux
/// `conversation/inlineThoughts.ts`), each block is a thought and the reply keeps only what the
/// model said to the person (cmux#74479).
enum InlineThoughts {
    /// One stretch of a message's text: the model's reasoning, or its words to the person.
    struct Part: Equatable, Sendable {
        var thought: Bool
        var text: String
    }

    /// The tag names models wrap their reasoning in.
    private static let names: Set<String> = ["think", "thinking", "thought", "reasoning"]

    /// `text` as its reasoning and its reply, in order; nil when it holds no reasoning block. An
    /// opening tag never closed (yet) makes the rest reasoning: the model is still thinking.
    static func parts(_ raw: String) -> [Part]? {
        // Most replies name no tag: one native scan each, no line walk (a streamed answer is
        // read again per token).
        guard mayHoldTag(raw) else { return nil }
        // Swift reads "\r\n" as one Character, which a search for "\n" skips: one line ending.
        let text = raw.contains("\r\n") ? raw.replacingOccurrences(of: "\r\n", with: "\n") : raw
        var parts: [Part] = []
        func push(_ thought: Bool, _ piece: Substring) {
            guard !piece.isEmpty else { return }
            if let last = parts.last, last.thought == thought {
                parts[parts.count - 1].text += piece
            } else {
                parts.append(Part(thought: thought, text: String(piece)))
            }
        }
        // The open fence, by its marker character and length: only a run of the same character at
        // least as long, with nothing after it, closes it. Tags inside one are code.
        var fence: (char: Character, length: Int)?
        var at = text.startIndex
        var from = text.startIndex
        var found = false
        // Whether a block may open on a line with text after its tag: at the start of the text, or
        // right after another block, with only blank lines between.
        func opensHere() -> Bool {
            isBlank(text[from..<at]) && (found || from == text.startIndex)
        }
        while at < text.endIndex {
            let lineEnd = text[at...].firstIndex(of: "\n").map { text.index(after: $0) } ?? text.endIndex
            let line = text[at..<lineEnd]
            let bare = withoutNewline(line)
            if let run = fenceRun(bare) {
                if let open = fence {
                    if run.char == open.char, run.length >= open.length, isBlank(run.rest) { fence = nil }
                } else {
                    fence = (run.char, run.length)
                }
                at = lineEnd
                continue
            }
            if fence != nil {
                at = lineEnd
                continue
            }
            // A closing tag with no opening one before it, alone on its line and followed by a blank
            // line or the end (DeepSeek's `</think>\n\n`): the template opened the block, so all
            // before it was reasoning.
            if !found, let tag = tag(bare), tag.closing, isBlank(tag.rest), !isBlank(text[text.startIndex..<at]) {
                let nextEnd = text[lineEnd...].firstIndex(of: "\n").map { text.index(after: $0) } ?? text.endIndex
                if isBlank(text[lineEnd..<nextEnd]) {
                    push(true, text[from..<at])
                    found = true
                    at = lineEnd
                    from = lineEnd
                    continue
                }
            }
            // An opening tag at the start of a line: alone on its line it opens anywhere; with text
            // after it (Gemini's `<thought>**Heading**`) only where a block can open.
            guard let tag = tag(bare), !tag.closing, isBlank(tag.rest) || opensHere() else {
                at = lineEnd
                continue
            }
            found = true
            push(false, text[from..<at])
            let bodyStart = tag.end
            guard let close = closeOf(text, from: bodyStart, name: tag.name) else {
                push(true, text[bodyStart...])
                from = text.endIndex
                at = text.endIndex
                break
            }
            push(true, text[bodyStart..<close.lowerBound])
            at = close.upperBound
            from = close.upperBound
        }
        guard found else { return nil }
        push(false, text[from...])
        return parts.compactMap { part in
            let cleaned = part.thought ? part.text.trimmingCharacters(in: .whitespacesAndNewlines) : droppingLeadingBlankLines(part.text)
            return isBlank(Substring(cleaned)) ? nil : Part(thought: part.thought, text: cleaned)
        }
    }

    /// The reply alone: `text` without its reasoning blocks (`text` itself when it holds none).
    static func reply(_ text: String) -> String {
        guard let parts = parts(text) else { return text }
        return parts.filter { !$0.thought }.map(\.text).joined(separator: "\n\n")
    }

    // MARK: Lines

    private static func mayHoldTag(_ text: String) -> Bool {
        guard text.contains("<") else { return false }
        for name in ["<think", "<thought", "<reasoning", "</think", "</thought", "</reasoning"]
        where text.range(of: name, options: .caseInsensitive) != nil {
            return true
        }
        return false
    }

    private static func isBlank(_ text: Substring) -> Bool {
        text.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
    }

    private static func withoutNewline(_ line: Substring) -> Substring {
        var line = line
        if line.last == "\n" { line = line.dropLast() }
        if line.last == "\r" { line = line.dropLast() }
        return line
    }

    /// Up to three spaces before a line's start (as Markdown allows); nil past that.
    private static func indent(_ line: Substring) -> Substring.Index? {
        var index = line.startIndex
        var spaces = 0
        while index < line.endIndex, line[index] == " " {
            spaces += 1
            if spaces > 3 { return nil }
            index = line.index(after: index)
        }
        return index
    }

    /// A tag at a line's start: its name (one of `names`), whether it closes, where it ends and what
    /// follows it on the line.
    private static func tag(_ line: Substring) -> (name: String, closing: Bool, end: String.Index, rest: Substring)? {
        guard var index = indent(line), index < line.endIndex, line[index] == "<" else { return nil }
        index = line.index(after: index)
        var closing = false
        if index < line.endIndex, line[index] == "/" {
            closing = true
            index = line.index(after: index)
        }
        let nameStart = index
        while index < line.endIndex, line[index].isLetter { index = line.index(after: index) }
        guard index < line.endIndex, line[index] == ">" else { return nil }
        let name = line[nameStart..<index].lowercased()
        guard names.contains(name) else { return nil }
        let end = line.index(after: index)
        return (name, closing, end, line[end...])
    }

    /// A fenced code block's fence (CommonMark): its marker run and what follows it.
    private static func fenceRun(_ line: Substring) -> (char: Character, length: Int, rest: Substring)? {
        guard let start = indent(line), start < line.endIndex else { return nil }
        let char = line[start]
        guard char == "`" || char == "~" else { return nil }
        var index = start
        var length = 0
        while index < line.endIndex, line[index] == char {
            length += 1
            index = line.index(after: index)
        }
        return length >= 3 ? (char, length, line[index...]) : nil
    }

    /// Where the block of `name` opened before `from` closes, counting the same tag opened inside it.
    private static func closeOf(_ text: String, from: String.Index, name: String) -> Range<String.Index>? {
        var depth = 1
        var index = from
        let open = "<\(name)>"
        let close = "</\(name)>"
        while let lt = text[index...].firstIndex(of: "<") {
            let rest = text[lt...]
            if rest.count >= close.count, rest.prefix(close.count).lowercased() == close {
                depth -= 1
                let end = text.index(lt, offsetBy: close.count)
                if depth == 0 { return lt..<end }
                index = end
            } else if rest.count >= open.count, rest.prefix(open.count).lowercased() == open {
                depth += 1
                index = text.index(lt, offsetBy: open.count)
            } else {
                index = text.index(after: lt)
            }
        }
        return nil
    }

    /// A reply's leading blank lines go, never its indentation (an indented code block's).
    private static func droppingLeadingBlankLines(_ text: String) -> String {
        var rest = Substring(text)
        while let newline = rest.firstIndex(of: "\n"), isBlank(rest[rest.startIndex..<newline]) {
            rest = rest[rest.index(after: newline)...]
        }
        return String(rest)
    }
}
