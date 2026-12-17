#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-17: the phone never writes into the terminal; what the session used to write there
/// ("[Detached: …]", "[The terminal's process exited]", "[This terminal is no longer open on the
/// Mac]") is the page's top toast now, in few words. The grace (``LinkNoticeGrace``) is long here,
/// so each line below shows at once by design, not because the gate passed.
@MainActor
@Suite struct TerminalEndNoticeTests {
    @MainActor final class Flag { var on = false }

    private func makeModel() -> TerminalModel {
        TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh",
                      quietStatus: QuietStatusGate(delay: .seconds(3600)), linkGrace: QuietStatusGate(delay: .seconds(3600)))
    }

    @Test func anExitIsTheMacsProcessExitedLine() {
        let model = makeModel()
        model.ingest(.connection(.attached))
        model.ingest(.exited(code: 1))
        let notice = model.pageNotice
        #expect(notice?.state.text == TerminalModel.processExitedLine)
        #expect(notice?.state.elementID == "terminal.connectionLine")
        // The Mac's list catches up later and says the same: one line, not two.
        model.shellEnded = true
        #expect(model.pageNotice?.state.text == TerminalModel.processExitedLine)
    }

    @Test func aTerminalClosedOnTheMacSaysSo() {
        let model = makeModel()
        model.ingest(.connection(.attached))
        model.ingest(.closedOnMac)
        #expect(model.pageNotice?.state.text == "This terminal is no longer open on the Mac")
        #expect(model.pageNotice?.state.offersRetry == false, "nothing to retry")
    }

    /// Disconnected on purpose: said at once (nothing comes back by itself), with Retry.
    @Test func aDisconnectedViewSaysWhoAtOnceWithRetry() async throws {
        let model = makeModel()
        let retried = Flag()
        model.reconnect = { retried.on = true }
        model.ingest(.connection(.attached))
        model.ingest(.connection(.disconnected(line: "Disconnected by Tim's iPad")))
        let notice = try #require(model.pageNotice)
        #expect(notice.state.text == "Disconnected by Tim's iPad")
        #expect(!notice.state.showsSpinner, "nothing is on its way")
        #expect(notice.state.offersRetry)
        notice.action?()
        for _ in 0..<100 where !retried.on { try await Task.sleep(for: .milliseconds(5)) }
        #expect(retried.on)
        model.ingest(.connection(.attached))
        #expect(model.pageNotice == nil)
    }

    /// A shell restarted in the same terminal writes again: its end is no longer news.
    @Test func outputAfterAnEndTakesTheLineDown() {
        let model = makeModel()
        model.ingest(.exited(code: 0))
        model.ingest(.output(Data("$ ".utf8)))
        #expect(model.pageNotice == nil)
    }

    @Test func aDisconnectedViewIsNotASendRefusal() {
        #expect(TerminalConnectionState.disconnected(line: "Disconnected by Tim's iPad").composerNotSentNotice == nil,
                "a send takes the view back and goes once attached")
        #expect(TerminalConnectionState.disconnected(line: "x").keepsWarmFrame)
        #expect(!TerminalConnectionState.disconnected(line: "x").isReaching)
    }
}
#endif
