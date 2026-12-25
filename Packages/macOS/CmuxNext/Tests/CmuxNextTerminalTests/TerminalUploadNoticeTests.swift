import AppKit
import CmuxNextWakeupsTestSupport
@testable import CmuxNextTerminal
import Foundation
import Testing

/// A file or image paste that uploads for over a second says so in its pane: the keys typed meanwhile wait and draw
/// nothing (``TerminalPasteHold``). The label's clock is the test's.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct TerminalUploadNoticeTests {
    private final class Pane {
        let clock = ManualClock()
        private(set) var reveals = 0
        private(set) lazy var label = TerminalStatusLabel(clock: clock, install: { _ in }, didReveal: { [weak self] in self?.reveals += 1 })

        /// Moves the clock and waits until the label that was due shows.
        func reveal(after time: Duration) async throws {
            let before = reveals
            try await clock.waitForSleeper()
            clock.advance(by: time)
            while reveals == before { await Task.yield() }
        }
    }

    private func link(_ label: TerminalStatusLabel, _ status: TerminalConnectionStatus) -> Bool {
        label.show(status, hostLoss: nil, cause: nil, stall: nil)
    }

    @Test func anUploadThatLastsSaysSoAndHowToEndIt() async throws {
        let pane = Pane()
        #expect(!pane.label.showUpload(true) && pane.label.shownText == nil && pane.label.isWaiting, "a quick upload flashes nothing")
        try await pane.reveal(after: .seconds(1))
        let text = try #require(pane.label.shownText)
        #expect(text == TerminalStatusBanner.uploadText && text.contains("Control-C"))
        #expect(pane.label.banner?.showsMark == false, "it says its words: the person can act on them")
        #expect(pane.label.showUpload(false) && pane.label.shownText == nil, "it goes with the upload")
    }

    @Test func anUploadOverWithinTheSecondShowsNothing() async throws {
        let pane = Pane()
        _ = pane.label.showUpload(true)
        try await pane.clock.waitForSleeper()
        pane.clock.advance(by: .milliseconds(900))
        _ = pane.label.showUpload(false)
        #expect(!pane.label.isWaiting && pane.label.shownText == nil && pane.label.banner == nil && pane.reveals == 0)
    }

    @Test func whatTheLinkSaysGoesFirst() async throws {
        let pane = Pane()
        _ = pane.label.showUpload(true)
        try await pane.reveal(after: .seconds(1))
        #expect(link(pane.label, .exited))
        #expect(pane.label.shownText == TerminalStatusBanner.text(for: .exited))
        #expect(link(pane.label, .connected))
        #expect(pane.label.shownText == TerminalStatusBanner.uploadText, "the upload still runs")
    }

    /// Whole path: the paste begins the wait, the end of the upload clears it.
    @Test func aSessionsLabelFollowsItsPastes() async throws {
        let clock = ManualClock()
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let session = TerminalSession(io: ClockedPasteIO(clock: clock, upload: .seconds(5), fails: false, predictsEcho: false))
        defer { session.close() }
        #expect(session.handOffFilePaste(TerminalPasteboardContents(fileURLs: [URL(fileURLWithPath: "/tmp/a.png")])))
        #expect(session.view.statusLabel.isWaiting, "the label waits out its second")
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        while session.view.statusLabel.isWaiting || session.view.statusLabel.shownText != nil { await Task.yield() }
        #expect(!session.input.pastes.any)
    }
}
