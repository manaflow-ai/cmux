#if os(iOS)
@testable import CmuxMobileMarkdown
import Testing

/// What VoiceOver reads for a web body before it draws, and what the text stand-in shows.
struct WebMarkdownSpeechTests {
    @Test func marksGoLinksReadByTheirTextPricesStay() {
        let spoken = WebMarkdownSpeech.spoken("**Deploy** costs $5 and $10 today. See [the docs](https://cmux.dev/docs) and run `make build`. Saved \\$3.")
        #expect(spoken.label == "Deploy costs $5 and $10 today. See the docs and run make build. Saved $3.")
        #expect(spoken.links == [WebMarkdownSpeech.Link(text: "the docs", url: "https://cmux.dev/docs")])
        #expect(spoken.math.isEmpty)
    }

    @Test func mathIsReadInWordsWithItsSourceKept() {
        let spoken = WebMarkdownSpeech.spoken("The ratio is $\\frac{a}{b}$, then $x^2 + y^2 = r^2$ and $\\sqrt{2} \\approx 1.41$, $\\alpha \\le \\beta$.")
        #expect(spoken.label == "The ratio is a over b, then x squared plus y squared equals r squared and the square root of 2 approximately 1.41, alpha less than or equal to beta.")
        #expect(spoken.math == ["\\frac{a}{b}", "x^2 + y^2 = r^2", "\\sqrt{2} \\approx 1.41", "\\alpha \\le \\beta"])
    }

    @Test func subscriptsFunctionsAndUnitsAreRead() {
        let spoken = WebMarkdownSpeech.spoken("Retry waits $d_n = \\min(d_{\\max}, d_0 2^n)$, about $4\\,\\text{s}$.")
        #expect(spoken.label == "Retry waits d sub n equals min (d sub max, d sub 0 2 to the power n), about 4 s.")
    }

    @Test func displayMathOnItsOwnLinesIsReadAsALine() {
        let spoken = WebMarkdownSpeech.spoken("Ratio:\n\n$$\n\\frac{\\frac{a}{b}}{c}\n$$\n\nDone.")
        #expect(spoken.label == "Ratio:\na over b over c\nDone.")
        #expect(spoken.math == ["\\frac{\\frac{a}{b}}{c}"])
    }

    @Test func codeIsReadAsWrittenAndHeadingsListsAndQuotesLoseTheirMarks() {
        let spoken = WebMarkdownSpeech.spoken("# Plan\n- step $a$\n> quoted\n```\nlet x = $y\n```")
        #expect(spoken.label == "Plan\nstep a\nquoted\nlet x = $y")
    }

    @Test func theStandInDropsMathDollarsAndKeepsPrices() {
        #expect(WebMarkdownSpeech.standIn("Costs $5 and $10; the ratio is $\\frac{a}{b}$ and \\$3 is off.")
            == "Costs $5 and $10; the ratio is \\frac{a}{b} and $3 is off.")
        #expect(WebMarkdownSpeech.standIn("$$\nx^2\n$$") == "x^2")
    }
}
#endif
