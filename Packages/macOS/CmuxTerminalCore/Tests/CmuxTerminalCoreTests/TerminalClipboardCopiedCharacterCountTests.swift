import Testing

@testable import CmuxTerminalCore

@Suite
struct TerminalClipboardCopiedCharacterCountTests {
    @Test func countsThePlainTextPayloadNotTheRichOne() {
        let representations = [
            TerminalClipboardRepresentation(mimeType: "text/html", string: "<b>héllo 👋🏽</b>"),
            TerminalClipboardRepresentation(mimeType: "text/plain;charset=utf-8", string: "héllo 👋🏽"),
        ]

        #expect(representations.copiedCharacterCount == 7)
    }

    @Test func countsTheFirstPayloadWhenNoneIsPlainText() {
        let representations = [
            TerminalClipboardRepresentation(mimeType: "text/html", string: "<b>x</b>"),
        ]

        #expect(representations.copiedCharacterCount == 8)
    }

    @Test func countsNothingForAnEmptyWrite() {
        #expect([TerminalClipboardRepresentation]().copiedCharacterCount == 0)
    }

    @Test func ignoresEmptyPayloadsMatchingPasteboardFiltering() {
        let representations = [
            TerminalClipboardRepresentation(mimeType: "text/plain", string: ""),
            TerminalClipboardRepresentation(mimeType: "text/html", string: "<b>x</b>"),
        ]

        #expect(representations.copiedCharacterCount == 8)
    }

    @Test func countsFirstNonEmptyPlainTextPayloadWhenAnEarlierOneIsEmpty() {
        let representations = [
            TerminalClipboardRepresentation(mimeType: "text/plain", string: ""),
            TerminalClipboardRepresentation(mimeType: "text/html", string: "<b>hello</b>"),
            TerminalClipboardRepresentation(mimeType: "text/plain; charset=utf-8", string: "hello"),
        ]

        #expect(representations.copiedCharacterCount == 5)
    }
}
