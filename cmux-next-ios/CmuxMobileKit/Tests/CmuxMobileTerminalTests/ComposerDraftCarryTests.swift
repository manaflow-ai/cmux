#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Leo, 2026-11-21: the link lagged "and my drafted message on ios in the f***ing round composer got
/// lost". A reconnect replaces the terminal's model (the placeholder or the dropped session gives
/// way to a new one): the draft, and a send the Mac never got, come along.
@MainActor
@Suite struct ComposerDraftCarryTests {
    @MainActor
    final class StubSession: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    func model() -> TerminalModel {
        TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "zsh")
    }

    @Test func aRebuiltTerminalKeepsTheDraft() {
        let before = model()
        before.ingest(.connection(.attached))
        before.composerText = "half a command"
        // The link drops; the reconnect builds a new model for the same tab.
        before.ingest(.connection(.reattaching(mac: "cosmic")))
        let after = model()
        after.adoptComposer(from: before)
        #expect(after.composerText == "half a command")
    }

    /// A new tab's placeholder had the composer focused (the keyboard up) when the Mac's terminal
    /// took it over: the live page's composer takes focus as it appears, so the keyboard stays up.
    @Test func aReplacedPageKeepsTheComposerFocus() {
        let before = model()
        before.focusComposer()
        let after = model()
        after.adoptComposer(from: before)
        #expect(after.composerFocusOnAppear)
        #expect(after.keyboardVisible == before.keyboardVisible)
        let unfocused = model()
        let later = model()
        later.adoptComposer(from: unfocused)
        #expect(!later.composerFocusOnAppear, "no focus is made up for a page that had none")
    }

    /// A page takes its keyboard down only on the update it stops taking input (a zoom, a swipe,
    /// the page menu). The tab New Tab slides in is built not taking input and its composer raises
    /// the keyboard mid-slide; the live host a takeover puts in its place is built the same way.
    /// Neither stopped, so the keyboard stays (I24: it rose and fell during the slide).
    @Test func onlyAPageThatStopsTakingInputTakesTheKeyboardDown() {
        #expect(TerminalTabPage.stopsTakingInput(wasInteractive: true, isInteractive: false))
        #expect(!TerminalTabPage.stopsTakingInput(wasInteractive: nil, isInteractive: false),
                "a page built mid-slide never took input")
        #expect(!TerminalTabPage.stopsTakingInput(wasInteractive: false, isInteractive: false),
                "a page still sliding in keeps the keyboard its composer raised")
        #expect(!TerminalTabPage.stopsTakingInput(wasInteractive: true, isInteractive: true))
        #expect(!TerminalTabPage.stopsTakingInput(wasInteractive: false, isInteractive: true))
    }

    @Test func aSendHeldForAnUnreachableMacComesBackWhenItsSessionIsReplaced() {
        let before = model()
        before.ingest(.connection(.reattaching(mac: "cosmic")))
        before.composerText = "make test"
        before.send()
        #expect(before.composerText.isEmpty)
        // Not acked yet: it is still the draft to keep.
        #expect(before.draftToKeep == "make test")
        let after = model()
        after.adoptComposer(from: before)
        #expect(after.composerText == "make test", "the old session stops with its hold: never silently lost")
        #expect(after.composerNotice == TerminalConnectionState.inputNotSentNotice)
    }

    @Test func theDraftIsWrittenAsItChangesAndGoesOnceSent() {
        let model = model()
        var kept: [String] = []
        model.onDraftChange = { [weak model] in kept.append(model?.draftToKeep ?? "?") }
        model.ingest(.connection(.attached))
        model.composerText = "ls"
        model.send()
        #expect(kept == ["ls", ""])
        // A cold start restores it, never over what is typed.
        model.restoreDraft("from disk")
        #expect(model.composerText == "from disk")
        model.restoreDraft("older")
        #expect(model.composerText == "from disk")
    }

    @Test func aHeldSendStaysTheDraftUntilTheTerminalIsBack() {
        let model = model()
        var kept: [String] = []
        model.onDraftChange = { [weak model] in kept.append(model?.draftToKeep ?? "?") }
        model.ingest(.connection(.reattaching(mac: "cosmic")))
        model.composerText = "deploy"
        model.send()
        #expect(model.draftToKeep == "deploy")
        // Attached again: the session's hold went out, so the draft goes.
        model.ingest(.connection(.attached))
        #expect(model.draftToKeep.isEmpty)
        #expect(kept.last == "")
    }
}
#endif
