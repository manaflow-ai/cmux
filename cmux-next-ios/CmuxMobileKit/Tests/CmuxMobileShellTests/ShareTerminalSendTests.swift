#if canImport(UIKit)
@testable import CmuxMobileShell
import Testing

/// A share to a terminal is submitted (Aziz, 2026-12-21): Return follows the paste whether or not
/// there is a message, so an agent CLI takes it as a prompt and a shell runs it as a command.
@Suite struct ShareTerminalSendTests {
    @Test func alwaysPressesReturn() {
        #expect(ShareMedia.terminalSend(paths: ["/p/a.png"], text: "").submit)
        #expect(ShareMedia.terminalSend(paths: [], text: "ls").submit)
        #expect(ShareMedia.terminalSend(paths: ["/p/a.png"], text: "What is this?").submit)
    }

    @Test func messageLeadsThePaths() {
        #expect(ShareMedia.terminalLine(paths: ["/Users/me/Crash report.pdf"], text: "cat")
            == "cat '/Users/me/Crash report.pdf'")
        #expect(ShareMedia.terminalLine(paths: ["/p/a.png", "/p/b.png"], text: "Compare these")
            == "Compare these /p/a.png /p/b.png")
    }

    @Test func noTrailingSpaceWhenSubmitted() {
        #expect(ShareMedia.terminalLine(paths: ["/p/a.png"], text: "") == "/p/a.png")
        #expect(ShareMedia.terminalLine(paths: [], text: "  echo hi \n") == "echo hi")
    }
}
#endif
