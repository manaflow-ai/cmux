import Testing
@testable import CmuxNextTerminal

/// The paste decision runs on ``TerminalPasteboardContents`` so the suite needs no
/// pasteboard server: a fleet test step has none, and there `NSPasteboard.setString`
/// returns false on any board, named or not (steps 42a180113a99a967bff08749,
/// e6356e4309c2331b1ed759e3, 57c30db644554fff8bb90ea1).
@MainActor
@Suite("Terminal pasteboard")
struct TerminalPasteboardTests {
    @Test func carriageReturnsBecomeNewlinesBeforePaste() {
        let contents = TerminalPasteboardContents(string: "first\rsecond\r\nthird")

        #expect(TerminalPasteboard.pasteText(from: contents) == "first\nsecond\nthird")
    }

    /// An empty OSC 52 write (`ESC ] 52 ; c ; BEL`, as a remote shell can send over SSH during a
    /// device-code login) must not replace the Mac's clipboard with nothing.
    @Test func anEmptyWriteIsBlankAndNeverReachesThePasteboard() {
        #expect(TerminalPasteboard.isBlank([]))
        #expect(TerminalPasteboard.isBlank([TerminalClipboardItem(mime: "text/plain", text: "")]))
        #expect(TerminalPasteboard.isBlank([
            TerminalClipboardItem(mime: "text/plain", text: ""),
            TerminalClipboardItem(mime: "text/html", text: ""),
        ]))
        #expect(!TerminalPasteboard.isBlank([TerminalClipboardItem(mime: "text/plain", text: "ABCD-1234")]))
        #expect(!TerminalPasteboard.isBlank([
            TerminalClipboardItem(mime: "text/plain", text: ""),
            TerminalClipboardItem(mime: "text/html", text: "<b>x</b>"),
        ]))
    }

    /// Ghostty supplies an HTML representation for styled terminal selections. cmux keeps only
    /// the plain item so rich-text destinations do not inherit terminal foreground/background colors.
    @Test func terminalCopyPublishesPlainTextOnly() {
        let items = [
            TerminalClipboardItem(mime: "text/plain", text: "red on black"),
            TerminalClipboardItem(mime: "text/html", text: "<span style=\"color:red;background:black\">red on black</span>"),
        ]

        let plainTextItems = TerminalPasteboard.plainTextItems(from: items)
        #expect(plainTextItems.map(\.mime) == ["text/plain"])
        #expect(plainTextItems.map(\.text) == ["red on black"])
        #expect(TerminalPasteboard.plainTextItems(from: [items[1]]).isEmpty)
    }
}
