import Foundation
import Testing
@testable import CmuxNextPages

@Suite("Wave 36A Pages pure Swift runtime parity")
struct Wave36APagesRuntimeParityTests {
    private static let refMIMETypeRegex = try? NSRegularExpression(
        pattern: #"^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+(; ?charset=[A-Za-z0-9_.-]+)?\z"#
    )
    private static let refClosingHashes = try? NSRegularExpression(pattern: #"(^|\s)#+\s*$"#)
    private static let refCleanReplacements: [(NSRegularExpression, String)] = [
        (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"),
        (#"</?[A-Za-z][^>]*>"#, ""),
        (#"(\*\*|__)(\S(?:.*?\S)?)\1"#, "$2"),
        (#"(?<![\w*])\*(\S(?:.*?\S)?)\*(?![\w*])"#, "$1"),
        (#"`([^`]*)`"#, "$1"),
        (#"\\([!-/:-@\[-`{-~])"#, "$1"),
    ].compactMap { p, t in (try? NSRegularExpression(pattern: p)).map { ($0, t) } }
    private static let refFrontMatterTrim = CharacterSet(charactersIn: " \t\"'")

    private static func refClean(_ text: String) -> String {
        var out = text
        for (regex, template) in refCleanReplacements {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        out = out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return out.count > DocumentTitleRule.titleLimit ? String(out.prefix(DocumentTitleRule.titleLimit)) + "…" : out
    }

    private static func refHeading(in text: String) -> String? {
        var lines = text.prefix(DocumentTitleRule.headLimit).split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
        if let first = lines.first, first.hasPrefix("\u{FEFF}") { lines[0] = first.dropFirst() }
        var index = 0
        if lines.first.map({ $0.trimmingCharacters(in: .whitespaces) == "---" }) == true,
           let close = lines.prefix(41).dropFirst().firstIndex(where: { ["---", "..."].contains($0.trimmingCharacters(in: .whitespaces)) }) {
            index = close + 1
            if let line = lines[1..<close].first(where: { $0.hasPrefix("title:") }) {
                let value = refClean(String(line.dropFirst(6)).trimmingCharacters(in: refFrontMatterTrim))
                if !value.isEmpty { return value }
            }
        }
        var fence: String?, comment = false, paragraph: [String] = []
        while index < lines.count {
            let raw = lines[index], line = raw.trimmingCharacters(in: .whitespaces)
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $1 == "\t" ? ($0 / 4 + 1) * 4 : $0 + 1 }
            index += 1
            if let open = fence {
                let run = line.prefix(while: { $0 == open.first })
                if indent < 4, run.count >= open.count, line.dropFirst(run.count).allSatisfy(\.isWhitespace) { fence = nil }
                continue
            }
            if comment {
                if line.contains("-->") { comment = false }
                continue
            }
            if indent > 3 {
                if !paragraph.isEmpty { paragraph.append(line) }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = String(line.prefix(while: { $0 == line.first }))
                paragraph = []
                continue
            }
            if line.hasPrefix("<!--") {
                comment = !line.contains("-->")
                paragraph = []
                continue
            }
            if line.isEmpty {
                paragraph = []
                continue
            }
            if line.hasPrefix("#") {
                let level = line.prefix(while: { $0 == "#" }).count
                let rest = line.dropFirst(level)
                if level <= 6, rest.isEmpty || rest.first == " " || rest.first == "\t" {
                    guard level == 1 else { return nil }
                    var title = rest.trimmingCharacters(in: .whitespaces)
                    if let match = refClosingHashes?.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                       let closing = Range(match.range, in: title) { title.removeSubrange(closing) }
                    let cleaned = refClean(title)
                    return cleaned.isEmpty ? nil : cleaned
                }
            }
            if !paragraph.isEmpty, line.allSatisfy({ $0 == "=" }) {
                let cleaned = refClean(paragraph.joined(separator: " "))
                return cleaned.isEmpty ? nil : cleaned
            }
            if !paragraph.isEmpty, line.allSatisfy({ $0 == "-" }) { return nil }
            paragraph.append(line)
        }
        return nil
    }

    @Test("validMIMEType and mimeType(forExtension:) parity across edge cases")
    func mimeTypeParity() {
        let mimeCases = [
            "", "/", "a/", "/b", "a/b", "text/html", "TEXT/HTML",
            "text/html; charset=utf-8", "text/html;charset=UTF-8",
            "text/html;  charset=utf-8", "text/html; charset=", "text/html;",
            "application/vnd.api+json; charset=iso-8859-1",
            "application/x-!#$&^_.+-/sub!#$&^_.+-; charset=A_0.-",
            "text/html\r\nX-Evil: 1", "text/html\n", "text/html ", " text/html",
            "text/html; charset=utf-8; extra=1", "text/html; CHARSET=utf-8",
            "text/html/extra", "image/svg+xml", "tëxt/html", "text/ht ml",
            "a/b; charset=utf/8", "a/b; charset=utf+8", "a/b; charset=utf_8",
        ]
        for sample in mimeCases {
            let expected: String? = Self.refMIMETypeRegex?.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) != nil ? sample : nil
            #expect(PageSchemeHandler.validMIMEType(sample) == expected, "validMIMEType mismatch for \(sample.debugDescription)")
        }

        let extensions = [
            "", "js", "JS", "mjs", "MJS", "css", "CSS", "html", "HTM", "json", "wasm",
            "svg", "png", "PNG", "jpg", "JPEG", "webp", "gif", "ico", "woff2", "WOFF2",
            "ttf", "otf", "txt", "pdf", "md", "ts", "tsx", "unknownext123", "café",
        ]
        for ext in extensions {
            let actual = PageSchemeHandler.mimeType(forExtension: ext)
            let lowerActual = PageSchemeHandler.mimeType(forExtension: ext.lowercased())
            #expect(actual == lowerActual, "case parity mismatch for \(ext)")
            #expect(!actual.isEmpty)
        }
    }

    @Test("DocumentTitleRule.heading and clean parity across markdown documents")
    func markdownHeadingAndCleanParity() {
        let longHeading = "# " + String(repeating: "word ", count: 60)
        let bigDoc = String(repeating: "Paragraph line with **markdown**.\n\n", count: 600) + "# Late Heading\n"
        let docs = [
            "", "\n", "   \t  ", "\u{FEFF}# BOM Heading\nBody",
            "# Simple Title", "# Title ###", "# Title   ###   ", "# C# Programming", "# ###",
            "## Subheading first\n# Later H1",
            "Setext Title\n===\nBody", "Line one\nLine two\n======", "Setext H2\n---\n# Later H1",
            "---\ntitle: \"Quoted Title\"\n---\n# Ignored H1",
            "---\nauthor: Leo\ntitle: 'Single Quoted'\n...\n# Ignored H1",
            "---\nnot closed\n" + String(repeating: "key: val\n", count: 42) + "# Real H1",
            "---\ntitle: \"\"\n---\n# Fallback H1",
            "```md\n# Inside fence\n```\n# Outside H1",
            "~~~~\n# Inside tilde fence\n~~~~~\n# After Tilde",
            "    # Indented code\n# Real H1",
            "<!--\n# Inside comment\n-->\n# After Comment",
            "<!-- inline -->\n# After Inline Comment",
            "# [Link **bold** *italic*](https://example.com) `code` <em>tag</em> \\*escaped\\*",
            "# \u{00A0}Café\u{00A0}Title\u{00A0}###\u{00A0}",
            "Line\r\n# After CRLF\nReal\n===",
            "Line\r\nNext\r# After CR\n",
            longHeading,
            bigDoc,
            "# First H1\n" + String(repeating: "x", count: 20_000),
        ]
        for doc in docs {
            #expect(DocumentTitleRule.heading(in: doc) == Self.refHeading(in: doc), "heading mismatch for: \(doc.prefix(60).debugDescription)")
        }

        let cleanCases = [
            "", "   ", "Already Clean Title", "  Leading  and   trailing \t\n spaces  ",
            "[label](url) ![img](src) <b>bold</b> **strong** __under__ *em* `code` \\#\\*\\[",
            "foo_bar_baz and a*b*c", "<b><i>nested</i></b>", "plain\twith\ttabs",
            String(repeating: "a", count: 250), String(repeating: "é", count: 250),
            "  \u{00A0}unicode\u{2003}spaces  ", "trailing backslash \\",
        ]
        for sample in cleanCases {
            #expect(DocumentTitleRule.clean(sample) == Self.refClean(sample), "clean mismatch for: \(sample.debugDescription)")
        }
    }

    @Test("ChromiumPageHostWire jsonString and BindingCall parity")
    func chromiumWireParity() {
        var samples = [
            "", "plain", "hello world", #"quote " and slash / and backslash \"#,
            "line1\nline2\r\ntab\tbell\u{0008}ff\u{000C}nul\u{0000}esc\u{001B}us\u{001F}",
            "</script><script>alert(1)</script>",
            "emoji 🚀 café 日本語 \u{2028} \u{2029}",
        ]
        for b in 0..<32 {
            samples.append("x\(UnicodeScalar(b).map(String.init) ?? "")y")
        }
        for s in samples {
            let expected: String
            if let data = try? JSONSerialization.data(withJSONObject: [s]),
               let arr = String(data: data, encoding: .utf8) {
                expected = String(arr.dropFirst().dropLast())
            } else {
                expected = "\"\""
            }
            #expect(ChromiumPageHostWire.jsonString(s) == expected, "jsonString mismatch for \(s.debugDescription)")
        }

        let reordered = #"{"params":{"name":"__cmuxPageHost","payload":"{}","executionContextId":4},"method":"Runtime.bindingCalled"}"#
        #expect(ChromiumPageHostWire.BindingCall(event: reordered) == ChromiumPageHostWire.BindingCall(event: #"{"method":"Runtime.bindingCalled","params":{"name":"__cmuxPageHost","payload":"{}","executionContextId":4}}"#))
        #expect(ChromiumPageHostWire.BindingCall(event: #"{"id":42,"result":{}}"#) == nil)
        #expect(ChromiumPageHostWire.BindingCall(event: #"{"method":"Network.requestWillBeSent","params":{}}"#) == nil)
    }

    @Test("IconPickerSymbolCatalog.lookup and PageDevServer.isHTML parity")
    func lookupAndIsHTMLParity() {
        let table = ["heart": 1, "person.crop": 2, "a.b": 3, "square.and.arrow": 4]
        let names = [
            "", "heart", "heart.fill", "heart.circle.fill", "person.crop.circle.badge.checkmark",
            "person", "square.and.arrow.up.on.square", "missing.symbol.name",
            ".heart", "heart.", "a..b", "a..b.c", "...",
        ]
        for name in names {
            var parts = name.split(separator: ".")
            var expected: Int? = nil
            while !parts.isEmpty {
                if let v = table[parts.joined(separator: ".")] { expected = v; break }
                parts.removeLast()
            }
            #expect(IconPickerSymbolCatalog.lookup(name, in: table) == expected, "lookup mismatch for \(name)")
        }

        let contentTypes: [String?] = [
            nil, "", ";", ";;", "text/html", "TEXT/HTML", "  Text/Html ; charset=utf-8",
            "\ttext/html\t; charset=utf-8", ";text/html", ";;text/html",
            "text/plain", "text/htmlx", "application/json", "\u{00A0}text/html",
        ]
        for ct in contentTypes {
            let expected: Bool
            if let essence = ct?.split(separator: ";", maxSplits: 1).first {
                expected = essence.trimmingCharacters(in: .whitespaces).lowercased() == "text/html"
            } else {
                expected = false
            }
            #expect(PageDevServer.isHTML(ct) == expected, "isHTML mismatch for \(String(describing: ct))")
        }
    }
}
