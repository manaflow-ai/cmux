import CmuxMobileMarkdown
import Testing

@Suite struct StreamTailTests {
    @Test func hidesAnOpenEmphasis() {
        #expect(MarkdownStreamTail("Short answer to *Make the transport").displayed == "Short answer to Make the transport")
    }

    @Test func keepsClosedEmphasis() {
        let text = "Short answer to *Make the transport* layer"
        #expect(MarkdownStreamTail(text).displayed == text)
    }

    @Test func hidesAnOpenStrongAndCode() {
        #expect(MarkdownStreamTail("This is **bold and `code").displayed == "This is bold and code")
    }

    @Test func leavesBulletsArithmeticAndSnakeCase() {
        let text = "* item with a * b and snake_case"
        #expect(MarkdownStreamTail(text).displayed == text)
    }

    @Test func onlyTheLastBlockChanges() {
        let text = "First *para\n\nSecond *open"
        #expect(MarkdownStreamTail(text).displayed == "First *para\n\nSecond open")
    }

    @Test func leavesOpenFencesAndMath() {
        let fence = "Run:\n\n```bash\nls *"
        #expect(MarkdownStreamTail(fence).displayed == fence)
        let math = "Cost:\n\n$$\nT * x"
        #expect(MarkdownStreamTail(math).displayed == math)
    }

    /// The tail is read as bytes (it runs on the main thread for every stretch of a streaming
    /// answer): text that is not ASCII reads as it did when it was read as characters.
    @Test func textThatIsNotASCIIReadsTheSame() {
        #expect(MarkdownStreamTail("Résumé *ouvert 日本語 😀").displayed == "Résumé ouvert 日本語 😀")
        #expect(MarkdownStreamTail("日本語 **太字 と `コード").displayed == "日本語 太字 と コード")
        // An underscore between letters of any script is part of a word.
        let word = "größe_über and 変数_名"
        #expect(MarkdownStreamTail(word).displayed == word)
        #expect(MarkdownStreamTail("naïve _ouvert").displayed == "naïve ouvert")
        // The keycap asterisk is one character, not a marker.
        let keycap = "Press *\u{FE0F}\u{20E3} to *dial* now"
        #expect(MarkdownStreamTail(keycap).displayed == keycap)
        // A fence, a table and display math after white space that is not ASCII stay as they are.
        let table = "Rows:\n\n\u{00A0}| a *b"
        #expect(MarkdownStreamTail(table).displayed == table)
        let block = "Été:\n\nPremier *para\n\nDeuxième ~~ouvert"
        #expect(MarkdownStreamTail(block).displayed == "Été:\n\nPremier *para\n\nDeuxième ouvert")
    }

    @Test func markersInsideCodeSpansDoNotCount() {
        let text = "Use `a*b` then *open"
        #expect(MarkdownStreamTail(text).displayed == "Use `a*b` then open")
    }
}
