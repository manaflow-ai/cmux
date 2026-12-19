import CmuxConversationCore
import Foundation

/// Chief's and agents' Markdown as the bubble's text and style runs, the
/// markers removed, as the Mac's Home draws the same message
/// (MessagesLabHome's `HomeMarkdown`; CMUX-20 for bold). Without it the phone
/// shows the raw stars, backticks and fences the Mac draws as styles.
///
/// The rules follow the Mac's, line by line:
/// - a fence line (``` or ~~~) goes, and the lines inside are code;
/// - `# Heading` (one to six `#` and a space) is bold, without its marks;
/// - a `-`, `*` or `+` bullet shows as `•` (`- - -` and `* * *` are rules);
/// - inline: `` `code` `` (backticks gone, one space each side trimmed when
///   both are there), `**bold**`/`__bold__`, `*italic*`/`_italic_` and
///   `~~strike~~`. A span's text does not start or end with a space, and `_`
///   spans sit on word boundaries (snake_case stays as written). Code is never
///   bold or italic; a span around a code span leaves the code plain code.
/// - a backslash before ASCII punctuation (`\*`) shows the punctuation alone.
/// Everything else (numbered items, tables, HTML) is untouched; links were
/// taken out before (`ConversationMarkdownLinks`). Offsets are UTF-16, like
/// the model's runs, links and mentions.
// lint:allow namespace-type -- pure helpers
enum ChiefMarkdown {
    struct Rendered: Equatable {
        var text: String
        var runs: [ConversationTextRun]
        var links: [ConversationTextLink]
        var mentions: [ConversationMention]
    }

    /// The characters that can start any rule; text without them is unchanged.
    private static let markers: Set<Character> = ["*", "_", "~", "`", "#", "-", "+", "\\"]

    /// `text` with its styled spans as runs; `links` and `mentions` (over
    /// `text`) moved onto the text without markers.
    static func render(
        _ text: String,
        links: [ConversationTextLink] = [],
        mentions: [ConversationMention] = []
    ) -> Rendered {
        let unchanged = Rendered(text: text, runs: [], links: links, mentions: mentions)
        guard text.contains(where: markers.contains) else { return unchanged }
        var pass = Pass(Array(text))
        pass.document()
        guard pass.out != text || !pass.runs.isEmpty else { return unchanged }
        let removed = pass.removed
        // A source offset's place in the new text: minus the removed units before it.
        func moved(_ offset: Int) -> Int {
            offset - removed.reduce(0) { sum, cut in
                cut.location < offset ? sum + min(cut.length, offset - cut.location) : sum
            }
        }
        let newLinks = links.compactMap { link -> ConversationTextLink? in
            let start = moved(link.location), end = moved(link.location + link.length)
            return end > start ? ConversationTextLink(location: start, length: end - start, url: link.url) : nil
        }
        let newMentions = mentions.compactMap { mention -> ConversationMention? in
            let start = moved(mention.location), end = moved(mention.end)
            return end > start ? ConversationMention(participantID: mention.participantID, location: start, length: end - start) : nil
        }
        return Rendered(text: pass.out, runs: pass.runs, links: newLinks, mentions: newMentions)
    }

    /// The live bubble's text: the same styles as the finished message.
    static func attributed(_ text: String) -> AttributedString {
        let rendered = render(text)
        guard !rendered.runs.isEmpty else { return AttributedString(rendered.text) }
        let source = rendered.text as NSString
        var result = AttributedString()
        var cursor = 0
        for run in rendered.runs {
            if run.location > cursor {
                result += AttributedString(source.substring(with: NSRange(location: cursor, length: run.location - cursor)))
            }
            var styled = AttributedString(source.substring(with: run.range))
            var intent: InlinePresentationIntent = []
            if run.style.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if run.style.contains(.italic) { intent.insert(.emphasized) }
            if run.style.contains(.strikethrough) { intent.insert(.strikethrough) }
            if run.style.contains(.code) { intent.insert(.code) }
            styled.inlinePresentationIntent = intent
            result += styled
            cursor = run.location + run.length
        }
        if cursor < source.length { result += AttributedString(source.substring(from: cursor)) }
        return result
    }

    /// One left-to-right pass: copies characters to `out`, drops markers
    /// (recorded in `removed`, source UTF-16) and records the styled output
    /// ranges in `runs`.
    private struct Pass {
        let c: [Character]
        /// UTF-16 offset of each character, plus the end.
        let offsets: [Int]
        var out = ""
        var outLength = 0
        var runs: [ConversationTextRun] = []
        var removed: [(location: Int, length: Int)] = []
        var style: ConversationTextStyle = []

        init(_ characters: [Character]) {
            c = characters
            var offsets = [0]
            offsets.reserveCapacity(characters.count + 1)
            for ch in characters { offsets.append(offsets[offsets.count - 1] + ch.utf16.count) }
            self.offsets = offsets
        }

        /// Line by line. A line break is written only when the next shown
        /// line starts, so a dropped fence line takes one break with it, as on
        /// the Mac, which joins its shown lines with breaks.
        mutating func document() {
            var i = 0
            var inFence = false
            var pendingBreak: Int?
            while i < c.count {
                var end = i
                while end < c.count, !c[end].isNewline { end += 1 }
                let next = end < c.count ? end + 1 : end
                let trimmed = String(c[i..<end]).trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inFence.toggle()
                    drop(i, next - i)
                } else {
                    if let pending = pendingBreak { copy(pending, pending + 1) }
                    if inFence {
                        style = .code
                        copy(i, end)
                        style = []
                    } else {
                        line(i, end)
                    }
                    pendingBreak = end < c.count ? end : nil
                }
                i = next
            }
            // Text that ends with a break ends with an empty line, which the Mac
            // shows; otherwise only fence lines followed this break, and it goes
            // with them.
            if let pending = pendingBreak {
                if c.last?.isNewline == true { copy(pending, pending + 1) } else { drop(pending, 1) }
            }
        }

        /// One line outside a fence: heading, bullet or paragraph text.
        private mutating func line(_ from: Int, _ to: Int) {
            var i = from
            while i < to, c[i] == " " || c[i] == "\t" { i += 1 }
            copy(from, i)
            let hashes = run(i, to, "#")
            if (1...6).contains(hashes), i + hashes < to, c[i + hashes] == " " {
                drop(i, hashes + 1)
                style = .bold
                inline(i + hashes + 1, to)
                style = []
                return
            }
            if i + 1 < to, c[i] == "-" || c[i] == "*" || c[i] == "+", c[i + 1] == " " {
                let mark = c[i]
                let rest = c[(i + 2)..<to]
                let isRule = rest.contains(mark) && rest.allSatisfy { $0 == mark || $0 == " " }
                if !isRule {
                    emit("•", replacing: i)
                    copy(i + 1, i + 2)
                    inline(i + 2, to)
                    return
                }
            }
            inline(i, to)
        }

        private mutating func inline(_ from: Int, _ to: Int) {
            var i = from
            while i < to {
                let ch = c[i]
                if ch == "\\", i + 1 < to, c[i + 1].isASCII, c[i + 1].isPunctuation || c[i + 1].isSymbol {
                    drop(i, 1)
                    copy(i + 1, i + 2)
                    i += 2
                    continue
                }
                if ch == "`" {
                    let ticks = run(i, to, "`")
                    if let close = closingTicks(i + ticks, to, ticks) {
                        var start = i + ticks, end = close
                        if end - start > 2, c[start] == " ", c[end - 1] == " " { start += 1; end -= 1 }
                        drop(i, start - i)
                        let outer = style
                        style = .code
                        copy(start, end)
                        style = outer
                        drop(end, close + ticks - end)
                        i = close + ticks
                    } else {
                        copy(i, i + ticks); i += ticks
                    }
                    continue
                }
                if ch == "*" || ch == "_" || ch == "~" {
                    let n = run(i, to, ch)
                    if let (added, width) = Self.delimiter(ch, n), let close = closing(i, to, ch, width) {
                        drop(i, width)
                        let outer = style
                        style.formUnion(added)
                        inline(i + width, close)
                        style = outer
                        drop(close, width)
                        i = close + width
                    } else {
                        copy(i, i + n); i += n
                    }
                    continue
                }
                copy(i, i + 1); i += 1
            }
        }

        private static func delimiter(_ ch: Character, _ n: Int) -> (ConversationTextStyle, Int)? {
            switch (ch, n) {
            case ("~", 2...): return (.strikethrough, 2)
            case ("~", _): return nil
            case (_, 2...): return (.bold, 2)
            default: return (.italic, 1)
            }
        }

        /// The closing delimiter of a span opened at `i`, skipping code spans:
        /// its text does not start or end with a space, and `_` spans sit on
        /// word boundaries.
        private func closing(_ i: Int, _ to: Int, _ ch: Character, _ width: Int) -> Int? {
            let start = i + width
            guard start < to, !c[start].isWhitespace else { return nil }
            if ch == "_", i > 0, c[i - 1].isLetter || c[i - 1].isNumber { return nil }
            var j = start + 1
            while j + width <= to {
                if c[j] == "\\" { j += 2; continue }
                if c[j] == "`" {
                    let ticks = run(j, to, "`")
                    j = closingTicks(j + ticks, to, ticks).map { $0 + ticks } ?? j + ticks
                    continue
                }
                if c[j..<(j + width)].allSatisfy({ $0 == ch }), !c[j - 1].isWhitespace {
                    let after = j + width
                    let longer = after < to && c[after] == ch
                    let boundary = ch != "_" || after >= to || !(c[after].isLetter || c[after].isNumber)
                    let doubled = width == 1 && j + 1 < to && c[j + 1] == ch
                    if !longer || width == 2, boundary, !doubled { return j }
                }
                j += 1
            }
            return nil
        }

        private func run(_ i: Int, _ to: Int, _ ch: Character) -> Int {
            var n = 0
            while i + n < to, c[i + n] == ch { n += 1 }
            return n
        }

        /// A run of exactly `ticks` backticks at or after `from`.
        private func closingTicks(_ from: Int, _ to: Int, _ ticks: Int) -> Int? {
            var j = from
            while j + ticks <= to {
                if c[j] == "`" {
                    let n = run(j, to, "`")
                    if n == ticks { return j }
                    j += n
                } else {
                    j += 1
                }
            }
            return nil
        }

        private mutating func copy(_ from: Int, _ to: Int) {
            guard from < to else { return }
            append(String(c[from..<to]), length: offsets[to] - offsets[from])
        }

        /// `shown` in place of the one character at `i`, of the same UTF-16 length.
        private mutating func emit(_ shown: Character, replacing i: Int) {
            precondition(shown.utf16.count == c[i].utf16.count)
            append(String(shown), length: shown.utf16.count)
        }

        private mutating func append(_ text: String, length: Int) {
            out.append(text)
            if !style.isEmpty {
                if let last = runs.last, last.style == style, last.location + last.length == outLength {
                    runs[runs.count - 1].length += length
                } else {
                    runs.append(ConversationTextRun(location: outLength, length: length, style: style))
                }
            }
            outLength += length
        }

        private mutating func drop(_ i: Int, _ n: Int) {
            guard n > 0 else { return }
            removed.append((offsets[i], offsets[i + n] - offsets[i]))
        }
    }
}
