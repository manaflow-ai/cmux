import Foundation
import Testing
@testable import CmuxNextNotifications

@Suite("Wave39CNotificationsRuntimeParity")
nonisolated struct Wave39CNotificationsRuntimeParityTests {
    private enum Baseline {
        static let headingRegex = try? NSRegularExpression(pattern: #"^#{1,6}\s+"#)
        static let quoteRegex = try? NSRegularExpression(pattern: #"^(>\s?)+"#)
        static let bulletRegex = try? NSRegularExpression(pattern: #"^[-*+]\s+"#)
        static let imageRegex = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\([^)]*\)"#)
        static let linkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]*\)"#)
        static let boldRegex = try? NSRegularExpression(pattern: #"(\*\*|__)(\S(?:.*?\S)?)\1"#)
        static let italicRegex = try? NSRegularExpression(pattern: #"(^|[^\w*])\*(\S(?:[^*]*?\S)?)\*(?![\w*])"#)
        static let strikeRegex = try? NSRegularExpression(pattern: #"~~(.+?)~~"#)

        static func replace(_ line: inout String, with regex: NSRegularExpression?, template: String) {
            guard let regex else { return }
            line = regex.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: template)
        }

        static func plainText(_ markdown: String, maxBodyCharacters: Int = 240) -> String {
            var lines: [String] = []
            var totalChars = 0
            var cursor = markdown.startIndex
            while cursor < markdown.endIndex {
                let nl = markdown[cursor...].firstIndex(of: "\n") ?? markdown.endIndex
                let raw = markdown[cursor..<nl]
                cursor = nl < markdown.endIndex ? markdown.index(after: nl) : markdown.endIndex
                var line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("```") || line.hasPrefix("~~~") || line.isEmpty { continue }
                if line.utf8.first == UInt8(ascii: "#") { replace(&line, with: headingRegex, template: "") }
                if line.utf8.first == UInt8(ascii: ">") { replace(&line, with: quoteRegex, template: "") }
                if let first = line.utf8.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "*") || first == UInt8(ascii: "+") {
                    replace(&line, with: bulletRegex, template: "• ")
                }
                if line.utf8.contains(UInt8(ascii: "[")) {
                    if line.utf8.contains(UInt8(ascii: "!")) { replace(&line, with: imageRegex, template: "$1") }
                    replace(&line, with: linkRegex, template: "$1")
                }
                if line.utf8.contains(UInt8(ascii: "*")) || line.utf8.contains(UInt8(ascii: "_")) {
                    replace(&line, with: boldRegex, template: "$2")
                    if line.utf8.contains(UInt8(ascii: "*")) { replace(&line, with: italicRegex, template: "$1$2") }
                }
                if line.utf8.contains(UInt8(ascii: "~")) { replace(&line, with: strikeRegex, template: "$1") }
                if line.utf8.contains(UInt8(ascii: "`")) { line = line.replacingOccurrences(of: "`", with: "") }
                line = line.trimmingCharacters(in: .whitespaces)
                if !line.isEmpty {
                    totalChars += line.count + (lines.isEmpty ? 0 : 1)
                    lines.append(line)
                    if totalChars > maxBodyCharacters { break }
                }
            }
            return clip(lines.joined(separator: "\n"), to: maxBodyCharacters, onWord: true)
        }

        static func clip(_ text: String, to limit: Int, onWord: Bool = false) -> String {
            guard text.count > limit, limit > 1 else { return text }
            var cut = text.prefix(limit - 1)
            if onWord, let space = cut.lastIndex(where: \.isWhitespace), cut.distance(from: space, to: cut.endIndex) < 30 {
                cut = cut[..<space]
            }
            return cut.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }

        static func nonEmpty(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        static func content(headline: String, posterSubtitle: String?, body: String, workspace: String?, tab: String?,
                            host: String?, plain: Bool = true, maxBody: Int = 240, maxName: Int = 40) -> NotificationBannerContent {
            let headline = headline.trimmingCharacters(in: .whitespacesAndNewlines)
            let poster = posterSubtitle.flatMap(nonEmpty)
            let text = plain ? plainText(body, maxBodyCharacters: maxBody) : body
            guard let workspace = workspace.flatMap(nonEmpty) else {
                return NotificationBannerContent(title: nonEmpty(headline) ?? tab.flatMap(nonEmpty) ?? "cmux", subtitle: poster, body: text)
            }
            let tabName = tab.flatMap(nonEmpty).flatMap { $0 == workspace ? nil : $0 }
            var title = clip(workspace, to: maxName)
            if let tabName { title += " › " + clip(tabName, to: maxName) }
            if let host = host.flatMap(nonEmpty) { title += " · " + host }
            var state = headline
            if let tabName, state.count > tabName.count + 1, state.hasPrefix(tabName + " ") {
                let rest = state.dropFirst(tabName.count + 1)
                state = rest.prefix(1).uppercased() + rest.dropFirst()
            }
            let subtitle = [nonEmpty(state), poster].compactMap { $0 }.joined(separator: " · ")
            return NotificationBannerContent(title: title, subtitle: subtitle.isEmpty ? nil : subtitle, body: text)
        }
    }

    @Test func plainTextDifferentialParity() {
        let formatter = NotificationBannerFormatter()
        let cases: [String] = [
            "",
            "   \n\t\n  ",
            "Simple plain line without markdown",
            "# Heading 1\n## Heading 2\n###### Heading 6\n####### Not heading",
            "> Quote\n>> Nested quote\n> > Spaced quote\n>>>No space",
            "- dash item\n* star item\n+ plus item\n-no space\n*emphasis*",
            "![alt text](https://example.com/a.png) and ![](empty.png)",
            "See [PR #42](https://github.com/a/b/pull/42) and [](empty) and [a [b]](url)",
            "Bold **word**, **two words**, __under__, **a **b**, ****, *****, ** spaced **",
            "Italic *one*, *two words*, 2*3*4, *a*b, a*b*, *a *b*, *a**b*, (*parens*), -*dash*",
            "Strike ~~old~~, ~~a~~ ~~b~~, ~~~~, ~~~~~, ~~x\ry~~",
            "Inline `code` and ``double`` and ```fence\ncode inside\n``` and ~~~tilde\nkept\n~~~",
            "Dollar $1 and $2 in [cost $100](https://pay.test) and **$200** and *rate $3*",
            "Unicode: café **naïve** *über* ~~日本語~~ [リンク](https://jp.test) ![🎉](x.png)",
            "Emoji combining: e\u{0301} **a\u{0308}b** *👩‍👩‍👧‍👦* `code`",
            "\u{00A0}NBSP leading\u{00A0}\n# \u{00A0}Heading\n> \u{00A0}Quote\n- \u{00A0}Bullet",
            "- **Bold bullet** with *italic* and [link](u) and ~~strike~~ and `tick`",
            String(repeating: "Long notification body word ", count: 25),
            String(repeating: "Supercalifragilisticexpialidocious", count: 12),
            "Line 1\r\nLine 2\r\n**bold** *italic* ~~strike~~",
        ]
        var checked = 0
        for sample in cases {
            #expect(formatter.plainText(sample) == Baseline.plainText(sample), "Mismatch on: \(sample.debugDescription)")
            checked += 1
        }
        let prefixes = ["", "  ", "## ", "> ", ">> ", "- ", "* ", "+ "]
        let bodies = [
            "plain text",
            "**bold** text",
            "__under__ text",
            "*italic* and 2*3*4",
            "~~old~~ new",
            "[link $1](url) ![img](src)",
            "`code` **a** *b* ~~c~~",
            "**café** *naïve* 🎉",
            "***triple*** ____quad____ ~~~~",
            "**a **b** *c *d* [e [f]](g)",
        ]
        let suffixes = ["", "   ", "\nsecond line", "\n```\nfenced\n```"]
        for p in prefixes {
            for b in bodies {
                for s in suffixes {
                    let md = p + b + s
                    #expect(formatter.plainText(md) == Baseline.plainText(md))
                    checked += 1
                }
            }
        }
        #expect(checked >= 340)
    }

    @Test func contentDifferentialParity() {
        let formatter = NotificationBannerFormatter()
        let headlines = ["", "  Claude finished  ", "Fix login needs input", "Fix login Needs input", "Fix login café", "αβγ done"]
        let posters: [String?] = [nil, "", "  ", "staging", "  prod  "]
        let workspaces: [String?] = [nil, "", "api-server", String(repeating: "w", count: 55)]
        let tabs: [String?] = [nil, "api-server", "Fix login", "Claude Code", String(repeating: "t", count: 50)]
        let hosts: [String?] = [nil, "", "test-host-1"]
        var count = 0
        for h in headlines {
            for p in posters {
                for w in workspaces {
                    for t in tabs {
                        for host in hosts {
                            let body = "- **Done** with `tests` for [PR](u)"
                            let got = formatter.content(headline: h, posterSubtitle: p, body: body, workspace: w, tab: t, host: host)
                            let exp = Baseline.content(headline: h, posterSubtitle: p, body: body, workspace: w, tab: t, host: host)
                            #expect(got == exp)
                            count += 1
                        }
                    }
                }
            }
        }
        #expect(count >= 1800)
    }
}
