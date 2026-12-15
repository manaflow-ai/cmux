@testable import CmuxNextImportSuggestions
import Foundation
import Testing

/// The classic import prompt is a short title and at most one line: the read save's line is only a caution that
/// applies, the one that ends terminals first, and nothing when none applies. The launch and Settings › Import show
/// the same line.
struct ClassicImportPreviewStringsTests {
    typealias Strings = ClassicImportPreviewStrings

    @Test func aSaveWithNoCautionHasNoLine() {
        #expect(Strings().line(app: "cmux", classicRunning: false) == nil)
    }

    @Test func anOpenClassicAsksToQuitItFirst() {
        #expect(Strings().line(app: "cmux NIGHTLY", classicRunning: true) == String(format: Strings.quitFirst, "cmux NIGHTLY"))
    }

    @Test func interruptedWorkspacesWinTheOneLine() {
        #expect(Strings(cleanup: 3).line(app: "cmux", classicRunning: true) == Strings.interruptedClose(3))
    }

    @Test func theLinesAreOneSentenceEach() {
        for line in [Strings.consentLine, String(format: Strings.quitFirst, "cmux"), Strings.interruptedClose(2)] {
            #expect(line.filter { $0 == "." }.count == 1, "\(line)")
        }
    }

    @Test func appNameFollowsTheClassicChannel() {
        #expect(Strings.appName("com.cmuxterm.app") == "cmux")
        #expect(Strings.appName("com.cmuxterm.app.nightly") == "cmux NIGHTLY")
        #expect(Strings.appName("com.cmuxterm.app.debug.foo") == "cmux DEV")
    }
}
