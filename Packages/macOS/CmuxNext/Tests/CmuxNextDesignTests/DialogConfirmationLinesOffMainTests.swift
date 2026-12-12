import AppKit
import CmuxNextCompat
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A confirmation's lines for the app's output log (opened, dismissed, answered) are written off the main thread
/// (`OutputLines`): the dialog center wrote them to standard error itself, and waited whenever the file or pipe behind
/// the app's output did. Behind a full pipe that nobody reads (`UnreadPipe`) such a write never returns.
@MainActor @Suite struct DialogConfirmationLinesOffMainTests {
    /// Draws nothing: the lines are the center's own.
    @MainActor final class ShowsNothing: CmuxDialogHosting {
        func show(_ dialog: CmuxDialogPresentation, in scope: CmuxDialogScope, scopeGone: @escaping () -> Void) {}
        func hide(_ dialog: CmuxDialogPresentation) {}
    }

    @Test func aConfirmationsLinesNeverWaitForStandardErrorsReader() async throws {
        let pipe = try UnreadPipe()
        pipe.fill()
        let output = OutputLines(descriptor: pipe.writer)
        let center = CmuxDialogCenter(host: ShowsNothing())
        center.output = output
        let spec = CmuxDialogSpec(title: "Quit cmux?", lines: [],
                                  buttons: [.cancel("Cancel"), CmuxDialogButton(id: "confirm", title: "Quit", role: .destructive)],
                                  identifier: "cmux.dialog.confirmation")
        var answers = 0
        let rescue = pipe.readAnyway(after: 2)
        // 50 questions asked and dismissed: three lines each. One write that waited for the reader takes the 2 s
        // until `readAnyway` lets it go.
        let spent = ContinuousClock().measure {
            for _ in 0..<50 {
                let id = center.present(spec, in: .app) { _ in answers += 1 }
                center.dismiss(id)
            }
        }
        rescue.cancel()
        #expect(spent < .seconds(1), "50 confirmations took the main actor \(spent): a write waited for standard error's reader")
        print("standard error lines: 50 confirmations behind a full pipe nobody reads, main actor \(spent)")
        #expect(answers == 50)
        #expect(output.counts.waiting == 150)
        let lines = pipe.lines(150)
        #expect(lines.count == 150)
        #expect(lines.prefix(3).map { $0.split(separator: " ").prefix(4).joined(separator: " ") }
            == ["dialog confirmation 1 opened", "dialog confirmation 1 dismissed", "dialog confirmation 1 answered"])
        #expect(lines.last?.hasPrefix("dialog confirmation 50 answered ") == true)
        await pipe.close { await output.settled() }
    }
}
