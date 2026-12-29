import Foundation
import Testing
@testable import CmuxNextWorkspaceNaming

@Suite("Wave50BWorkspaceNamingRuntimeParityTests")
struct Wave50BWorkspaceNamingRuntimeParityTests {
    private static func refSnippet(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > WorkspaceActivityName.snippetLimit
            ? String(line.prefix(WorkspaceActivityName.snippetLimit - 1)) + "…"
            : line
    }

    private static func refClean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(NewWorkspaceName.maxLength))
    }

    private static func refNameFromReply(_ reply: String) -> String? {
        guard var line = reply.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        if let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "name" {
            line = String(line[line.index(after: colon)...])
        }
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"\u{27}`“”‘’*#").union(.whitespaces))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        let words = trimmed.split(whereSeparator: \.isWhitespace).prefix(WorkspaceActivityName.maxWords)
        return refClean(words.joined(separator: " "))
    }

    private static func refPrompt(_ tabs: [WorkspaceActivityName.Tab]) -> String {
        var text = [
            "Name this workspace in 2 to 5 words from what its tabs show.",
            "Reply with the name only: no quotes, no punctuation at the end, no explanation.",
            "",
            "Tabs:",
        ].joined(separator: "\n")
        for tab in tabs {
            let lines: [String]
            switch tab {
            case let .chat(title, prompts):
                lines = ["- Agent chat" + (title.map { ": \($0)" } ?? "")] + prompts.map { "  - asked: \($0)" }
            case let .terminal(folder, title):
                lines = ["- Terminal" + (folder.map { " in \($0)" } ?? "") + (title.map { ": \($0)" } ?? "")]
            case let .browser(title):
                lines = ["- Web page" + (title.map { ": \($0)" } ?? "")]
            }
            let next = text + "\n" + lines.joined(separator: "\n")
            guard next.utf8.count <= WorkspaceActivityName.promptByteLimit else { break }
            text = next
        }
        return text
    }

    @Test func snippetMatchesReferenceAcrossASCIIUnicodeAndBoundaries() {
        let samples: [String?] = [
            nil, "", " ", "\t\n\r\u{000B}\u{000C}", "hello", "  hello   world \t\n next ",
            "a\r\nb\r\n\r\nc",
            String(repeating: "a", count: 119),
            String(repeating: "a", count: 120),
            String(repeating: "a", count: 121),
            String(repeating: "a", count: 119) + "   b",
            String(repeating: "a", count: 118) + "   b",
            String(repeating: "word ", count: 60),
            "  \u{00A0}NBSP\u{00A0}  hello  ",
            "🚀  launch\u{2028}rocket\u{2029}now  " + String(repeating: "界", count: 130),
            "e\u{0301} " + String(repeating: "e\u{0301}", count: 125),
            String(repeating: "x", count: 119) + "   ",
            String(repeating: "x", count: 120) + "   ",
        ]
        for sample in samples {
            #expect(WorkspaceActivityName.snippet(sample) == Self.refSnippet(sample))
        }
    }

    @Test func cleanMatchesReferenceAcrossASCIIUnicodeAndBoundaries() {
        let samples: [String?] = [
            nil, "", "   ", "\t\n\r ", "Clean Title", "  Leading & trailing  ",
            "Line1\nLine2", "Line1\n\n\nLine2", "Line1 \n Line2", "a  \t  b",
            " \n\t\n ", "\r\n  hello\r\nworld  \r\n",
            String(repeating: "a", count: 79),
            String(repeating: "a", count: 80),
            String(repeating: "a", count: 81),
            String(repeating: "a", count: 79) + "\nbb",
            "  " + String(repeating: "a", count: 85) + "  ",
            "\u{00A0}non-breaking\u{00A0}", "héllo\u{2028}wörld", "🚀\n🎉\n" + String(repeating: "界", count: 85),
            "prefix\u{000B}vt\u{000C}ff\rreturn\nlf",
        ]
        for sample in samples {
            #expect(NewWorkspaceName.clean(sample) == Self.refClean(sample))
        }
    }

    @Test func nameFromReplyMatchesReferenceAcrossFormatsAndUnicode() {
        let samples: [String] = [
            "", "   \n\t\n  ",
            "\"Login Bug Fix\"\n\nThis workspace is about login.",
            "Name: Release notes draft.",
            "NAME:   **Sidebar drag polish!!**  ",
            "name: \"\"...!!!",
            "Name: one two three four five six seven",
            "Title: Not a name label",
            "  \n\r\n  # `API Cache Tuning`!\nsecond line",
            "“Smart Quoted Name”!",
            "‘Single Smart’ — café 日本語 🚀",
            String(repeating: "a", count: 100),
            String(repeating: "a", count: 79) + " nextword",
            "a\tb   c\td e f g",
            "Name:\t\"  spaced   words  \"...",
            "  \u{00A0}  \n  Name: Café Auth Fix.",
        ]
        for sample in samples {
            #expect(WorkspaceActivityName.name(fromReply: sample) == Self.refNameFromReply(sample))
        }
    }

    @Test func promptMatchesReferenceAcrossTabShapesAndBudgetBoundary() {
        let cases: [[WorkspaceActivityName.Tab]] = [
            [],
            [.browser(title: "Docs")],
            [.terminal(folder: "/Users/me/repo", title: nil), .terminal(folder: nil, title: "vim")],
            [.chat(title: nil, prompts: ["only prompt"]), .chat(title: "Chat", prompts: ["a", "b", "c"])],
            (0..<12).map { i in
                .chat(title: "Chat \(i) 日本語", prompts: [
                    String(repeating: "界", count: 100),
                    String(repeating: "a", count: 120),
                ])
            },
        ]
        for tabs in cases {
            let activity = WorkspaceActivityName(tabs: tabs)
            #expect(activity.prompt == Self.refPrompt(activity.tabs))
        }
    }

    @Test func lastPathComponentAndPlaceholdersMatchNSStringAndCaseInsensitiveRules() {
        let paths = [
            "", "/", "///", "/Users/me/repo", "/Users/me/repo/", "/Users/me/repo///",
            "repo", "repo/", "a/b/c", "/日本語/フォルダ/", "/a///b/c/",
        ]
        for path in paths {
            #expect(NewWorkspaceName.lastPathComponent(path) == (path as NSString).lastPathComponent)
        }
        let placeholders = ["about:blank", "ABOUT:BLANK", "Chrome://NewTab", "CHROME://NEWTAB/"]
        for title in placeholders {
            let tab = NewWorkspaceName.Tab(kind: .page, userName: nil, title: title, pageTitle: nil, url: nil, cwd: nil)
            #expect(NewWorkspaceName.forTab(tab) == nil)
        }
        let browserTab = NewWorkspaceName.Tab(
            kind: .browser, userName: nil, title: "Fallback", pageTitle: "Live Page",
            url: "https://www.example.com/path", cwd: nil
        )
        #expect(NewWorkspaceName.forTab(browserTab) == "Live Page")
        let browserHostOnly = NewWorkspaceName.Tab(
            kind: .browser, userName: nil, title: "https://www.example.com/path",
            pageTitle: nil, url: "https://www.example.com/path", cwd: nil
        )
        #expect(NewWorkspaceName.forTab(browserHostOnly) == "example.com")
    }
}
