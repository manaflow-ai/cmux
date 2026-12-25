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
            == "Costs $5 and $10; the ratio is a/b and $3 is off.")
        #expect(WebMarkdownSpeech.standIn("$$\nx^2\n$$") == "x²")
    }

    /// The Feed's math row stood in with its TeX source ("d_n = \\min\\left(d_{\\max},\\; …") until its web view drew it, then
    /// jumped to the drawing (2026-12-17, video): the stand-in reads as the drawing does now.
    @Test func theStandInReadsMathAsItIsDrawn() {
        let tex = #"d_n = \min\left(d_{\max},\; d_0 \cdot 2^{n}\right) \cdot (1 + \epsilon), \quad \epsilon \sim \mathcal{U}(-0.2, 0.2)"#
        #expect(WebMarkdownSpeech.glyphs(tex: tex) == "dₙ = min(dₘₐₓ, d₀ · 2ⁿ) · (1 + ε), ε ∼ U(−0.2, 0.2)")
        #expect(WebMarkdownSpeech.glyphs(tex: #"d_0 = 250\,\text{ms}"#) == "d₀ = 250 ms")
        #expect(WebMarkdownSpeech.glyphs(tex: #"\frac{a+b}{2}"#) == "(a+b)/2")
        #expect(WebMarkdownSpeech.glyphs(tex: #"x_{ij}"#) == "xᵢⱼ")
        // No raised N: the exponent keeps its caret, so it never reads as a product.
        #expect(WebMarkdownSpeech.glyphs(tex: #"\sum_{n=0}^{N-1}"#) == "∑ₙ₌₀^(N−1)")
        let body = "The backoff:\n\n$$\n\(tex)\n$$\n\nWith $d_0 = 250\\,\\text{ms}$ it waits."
        let shown = WebMarkdownSpeech.standIn(body)
        #expect(shown == "The backoff:\n\ndₙ = min(dₘₐₓ, d₀ · 2ⁿ) · (1 + ε), ε ∼ U(−0.2, 0.2)\n\nWith d₀ = 250 ms it waits.")
        #expect(!shown.contains("\\"))
    }
}
#endif
