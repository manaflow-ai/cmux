import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileChief

/// Chief's Markdown draws on the phone as the Mac's Home draws it
/// (MessagesLabHome `HomeMarkdown`; its HomeMarkdownBoldParityTests checks the
/// same inputs): bold (CMUX-20), italic, strikethrough and code, the markers gone.
@Suite struct ChiefMarkdownTests {
    /// The substrings of the runs with exactly `style`.
    private func spans(_ rendered: ChiefMarkdown.Rendered, _ style: ConversationTextStyle) -> [String] {
        let text = rendered.text as NSString
        return rendered.runs.filter { $0.style == style }.map { text.substring(with: $0.range) }
    }

    private func bold(_ rendered: ChiefMarkdown.Rendered) -> [String] { spans(rendered, .bold) }

    @Test func strongEmphasisBecomesBoldRuns() {
        let rendered = ChiefMarkdown.render("**#36125 is green** at 64d6b1b and __done__.")
        #expect(rendered.text == "#36125 is green at 64d6b1b and done.")
        #expect(bold(rendered) == ["#36125 is green", "done"])
    }

    @Test func codeIsNeverBold() {
        // The Mac's text for the same input (HomeMarkdownBoldParityTests.codeIsNeverBold).
        let span = ChiefMarkdown.render("Run `**not bold**` then **see `cmux ls` now**.")
        #expect(span.text == "Run **not bold** then see cmux ls now.")
        #expect(bold(span) == ["see ", " now"])
        #expect(spans(span, .code) == ["**not bold**", "cmux ls"])

        let fence = "Before **a**\n```\nlet x = **y**\n```\n~~~\n__init__\n~~~\nAfter **b**"
        let fenced = ChiefMarkdown.render(fence)
        #expect(fenced.text == "Before a\nlet x = **y**\n__init__\nAfter b")
        #expect(bold(fenced) == ["a", "b"])
        #expect(spans(fenced, .code) == ["let x = **y**", "__init__"])
    }

    /// The mock's message from the report: the command shows without its backticks, in code.
    @Test func codeSpanLosesItsBackticks() {
        let rendered = ChiefMarkdown.render("**Heads up:** Claude in cmux is asking to run `cargo test -p cmux-mobile-link`. Want me to allow it?")
        #expect(rendered.text == "Heads up: Claude in cmux is asking to run cargo test -p cmux-mobile-link. Want me to allow it?")
        #expect(bold(rendered) == ["Heads up:"])
        #expect(spans(rendered, .code) == ["cargo test -p cmux-mobile-link"])
        // One space each side goes when both are there; a double-tick span holds a backtick.
        #expect(ChiefMarkdown.render("`` a`b ``").text == "a`b")
        #expect(ChiefMarkdown.render("an `unclosed tick").text == "an `unclosed tick")
    }

    @Test func italicAndStrikethrough() {
        let rendered = ChiefMarkdown.render("*italic* and _also_, ~~gone~~ and **bold _italic_**")
        #expect(rendered.text == "italic and also, gone and bold italic")
        #expect(spans(rendered, .italic) == ["italic", "also"])
        #expect(spans(rendered, .strikethrough) == ["gone"])
        #expect(bold(rendered) == ["bold "])
        #expect(spans(rendered, [.bold, .italic]) == ["italic"])
    }

    @Test func escapesShowThePunctuationAlone() {
        let rendered = ChiefMarkdown.render("\\*\\*literal\\*\\* and \\`tick\\`")
        #expect(rendered.text == "**literal** and `tick`")
        #expect(rendered.runs.isEmpty)
    }

    @Test func headingsAndBullets() {
        let rendered = ChiefMarkdown.render("## Status\n- one\n  * **two**\n+ three\n- - -\n#36125 stays")
        #expect(rendered.text == "Status\n• one\n  • two\n• three\n- - -\n#36125 stays")
        #expect(bold(rendered) == ["Status", "two"])
    }

    @Test func fenceLinesTakeOneBreakWithThem() {
        #expect(ChiefMarkdown.render("```swift\nlet a = 1\n```").text == "let a = 1")
        #expect(ChiefMarkdown.render("a\n```\nb\n```\nc").text == "a\nb\nc")
        #expect(ChiefMarkdown.render("a\n```\nb\n```\n").text == "a\nb\n")
        #expect(ChiefMarkdown.render("**a**\n").text == "a\n")
    }

    @Test func plainMarkdownIsUntouched() {
        for text in [
            "snake__case__name and file__name",
            "2 ** 3 is eight; a ** b",
            "** spaced ** and **unclosed",
            "2 * 3 = 6 and a_b_c",
            "| a | b |\n|---|---|",
            "",
        ] {
            let rendered = ChiefMarkdown.render(text)
            #expect(rendered.text == text, "\(text)")
            #expect(rendered.runs.isEmpty, "\(text)")
        }
    }

    @Test func boldInsideATableCell() {
        let rendered = ChiefMarkdown.render("| **PR** | state |\n| #1 | **green** |")
        #expect(rendered.text == "| PR | state |\n| #1 | green |")
        #expect(bold(rendered) == ["PR", "green"])
    }

    @Test func multibyteTextKeepsUTF16Ranges() {
        let rendered = ChiefMarkdown.render("🚀 **ship ✅ it** now")
        #expect(rendered.text == "🚀 ship ✅ it now")
        #expect(bold(rendered) == ["ship ✅ it"])
    }

    @Test func linksAndMentionsMoveWithTheText() throws {
        // "**Done** see PR #1 @Chief" after link extraction of "[PR #1](…)".
        let text = "**Done** see **PR #1** @Chief"
        let link = ConversationTextLink(location: 13, length: 9, url: try #require(URL(string: "https://github.com/manaflow-ai/cmux/pull/1")))
        let mention = ConversationMention(participantID: "agent_mux", location: 23, length: 6)
        let rendered = ChiefMarkdown.render(text, links: [link], mentions: [mention])
        let shown = rendered.text as NSString
        #expect(rendered.text == "Done see PR #1 @Chief")
        #expect(shown.substring(with: try #require(rendered.links.first).range) == "PR #1")
        #expect(shown.substring(with: try #require(rendered.mentions.first).nsRange) == "@Chief")
    }

    @Test func wireMessagesFromChiefCarryBoldAndMineStayAsTyped() throws {
        let wire = ChiefWire(identity: .standard)
        let part: [String: Any] = ["type": "text", "text": "**Review:** SHIP at [`64d6b1b`](https://github.com/manaflow-ai/cmux/commit/64d6b1b)."]
        let chief = try #require(wire.message(["id": "m1", "seq": 1, "author": wire.identity.chiefID, "parts": [part], "reactions": []], peerReadSeq: 0))
        #expect(chief.text == "Review: SHIP at 64d6b1b.")
        #expect(chief.textRuns == [ConversationTextRun(location: 0, length: 7, style: .bold), ConversationTextRun(location: 16, length: 7, style: .code)])
        #expect((chief.text as NSString).substring(with: try #require(chief.links.first).range) == "64d6b1b")

        let mine = try #require(wire.message(["id": "m2", "seq": 2, "author": wire.identity.meID, "parts": [["type": "text", "text": "**typed**"]], "reactions": []], peerReadSeq: 0))
        #expect(mine.text == "**typed**")
        #expect(mine.textRuns.isEmpty)
    }

    @Test func liveBubbleIsStyledToo() {
        let attributed = ChiefMarkdown.attributed("so far **green**, `ok` ~~no~~")
        #expect(String(attributed.characters) == "so far green, ok no")
        let intents = attributed.runs.map { run -> String in
            let intent = run.inlinePresentationIntent ?? []
            let mark = intent.contains(.stronglyEmphasized) ? "b" : intent.contains(.code) ? "c" : intent.contains(.strikethrough) ? "s" : "-"
            return String(attributed[run.range].characters) + ":" + mark
        }
        #expect(intents == ["so far :-", "green:b", ", :-", "ok:c", " :-", "no:s"])
    }
}
