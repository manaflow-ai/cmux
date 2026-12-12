#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-04: "no reconnecting or mini-notifications should appear here in the composer
/// bar, move everything to the top overlaying toast". What the terminal page used to say in its
/// dock is its top toast's notice (``TerminalModel/pageNotice``): the same words and identifiers,
/// the button the line had (Retry, Restart Shell Here), and a dismissal that clears a note.
@MainActor
@Suite struct TerminalPageNoticeTests {
    @MainActor final class Flag { var on = false }

    private func makeModel(delay: Duration = .zero) -> TerminalModel {
        TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh",
                      quietStatus: QuietStatusGate(delay: delay), linkGrace: QuietStatusGate(delay: delay))
    }

    @Test func anAttachedTerminalSaysNothing() {
        let model = makeModel()
        model.ingest(.connection(.attached))
        #expect(model.pageNotice == nil)
    }

    /// The connection's line, with Retry while the phone reaches for the Mac, spinner and all.
    @Test func theConnectionLineIsTheToastWithRetry() async throws {
        let model = makeModel()
        let retried = Flag()
        model.reconnect = { retried.on = true }
        model.ingest(.connection(.reattaching(mac: "Demo Mac")))
        let notice = try #require(model.pageNotice)
        #expect(notice.state.text == "Reconnecting to Demo Mac…")
        #expect(notice.state.showsSpinner)
        #expect(notice.state.offersRetry && notice.state.actionTitle == nil, "the button reads Retry")
        #expect(notice.state.elementID == "terminal.connectionLine")
        #expect(notice.state.actionID == "terminal.retry")
        notice.action?()
        for _ in 0..<100 where !retried.on { try await Task.sleep(for: .milliseconds(5)) }
        #expect(retried.on)
        model.ingest(.connection(.offline(mac: "Demo Mac")))
        #expect(model.pageNotice?.state.showsSpinner == false, "an offline Mac is not being reached")
        model.ingest(.connection(.attached))
        #expect(model.pageNotice == nil, "gone once attached")
    }

    /// Aziz, 2026-12-04: the toast shows "only after a grace period of about 3–4 s, so short blips
    /// show nothing". The page's line waits the link's grace (``LinkNoticeGrace/delay``), as the
    /// Workspaces toast does, not the 10 s quiet bound it waited before: an outage shorter than it
    /// says nothing.
    /// Without Retry the line is a state the person can do nothing about, so it waits the shared
    /// quiet bound instead (docs/handbook/connection-state-with-no-action-or-bound.md in cmuxterm-hq).
    @Test func theLineWaitsTheLinksGrace() {
        let model = TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh")
        #expect(model.linkGrace.delay == LinkNoticeGrace.delay)
        #expect(model.quietStatus.delay == QuietStatusGate.threshold, "with nothing to tap: the shared bound")
        #expect(LinkNoticeGrace.delay >= .seconds(3) && LinkNoticeGrace.delay <= .seconds(4), "about 3-4 s")
        model.reconnect = {}
        model.ingest(.connection(.attached))
        model.ingest(.connection(.reattaching(mac: "Demo Mac")))
        #expect(model.pageNotice == nil, "nothing the moment the link drops")
        model.ingest(.connection(.offline(mac: "Demo Mac")))
        #expect(model.pageNotice == nil, "an offline Mac waits the same grace")
    }

    /// The gate follows Retry: with it, the link's grace; with nothing to tap, the shared bound.
    @Test func withoutRetryTheLineWaitsTheSharedBound() {
        let model = TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh",
                                  quietStatus: QuietStatusGate(delay: QuietStatusGate.threshold), linkGrace: QuietStatusGate(delay: .zero))
        model.ingest(.connection(.attached))
        model.ingest(.connection(.reattaching(mac: "Demo Mac")))
        #expect(model.pageNotice == nil, "no Retry: the shared bound")
        model.reconnect = {}
        #expect(model.pageNotice?.state.text == "Reconnecting to Demo Mac…", "with Retry: the link's grace (zero here)")
        #expect(model.pageNotice?.state.actionID == "terminal.retry")
    }

    @Test func anEndedShellOffersRestartShellHere() async throws {
        let model = makeModel()
        model.ingest(.connection(.attached))
        let restarted = Flag()
        model.restartShell = { restarted.on = true }
        model.shellEnded = true
        let notice = try #require(model.pageNotice)
        #expect(notice.state.text == "Process exited")
        #expect(notice.state.actionTitle == TerminalModel.restartShellTitle)
        #expect(notice.state.actionID == "terminal.restartShell")
        notice.action?()
        for _ in 0..<100 where !restarted.on { try await Task.sleep(for: .milliseconds(5)) }
        #expect(restarted.on)
    }

    /// A send that did not go says so at once, over the connection's line; a dismissal clears it.
    @Test func aSendThatDidNotGoComesFirstAndADismissalClearsIt() throws {
        let model = makeModel()
        model.ingest(.connection(.reattaching(mac: "Demo Mac")))
        model.composerNotice = TerminalConnectionState.composerSendNotSentNotice
        model.attachmentError = "Couldn't send log.txt: the Mac refused it"
        let notSent = try #require(model.pageNotice)
        #expect(notSent.state.text == TerminalConnectionState.composerSendNotSentNotice)
        #expect(notSent.state.elementID == "terminal.composer.notSent")
        #expect(!notSent.state.offersRetry, "Send retries it: the draft is back in the composer")
        notSent.dismiss?()
        #expect(model.composerNotice == nil)
        let failed = try #require(model.pageNotice)
        #expect(failed.state.elementID == "terminal.composer.attachmentError")
        failed.dismiss?()
        #expect(model.attachmentError == nil)
        #expect(model.pageNotice?.state.elementID == "terminal.connectionLine", "the connection's line is left")
    }
}
#endif
