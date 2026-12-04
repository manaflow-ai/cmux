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

    /// The tab New Tab slides in raises its keyboard once it rests, not mid-slide: the keyboard's
    /// first show held the main thread 370-800 ms and the slide lost those frames (I24, 17 Pro on a
    /// quiet host). A focus asked for while the page takes no input waits, and is taken on the update
    /// the page starts to.
    @Test func aFocusAskedMidSlideWaitsForThePageToRest() {
        let m = model()
        // Asked before the page existed (New Tab asks as it makes the tab): the field may be made
        // then, but what it reads as it reaches the window is the page's state at that moment.
        m.focusComposer()
        #expect(m.composerFocusAllowed)
        m.pageTakesInputChanged(false)
        #expect(!m.composerFocusAllowed, "a field reaching the window mid-slide does not take focus")
        let before = m.composerFocusRequest
        m.focusComposer()
        #expect(m.composerFocusRequest == before, "no focus request while the page slides")
        #expect(!m.composerFocusesOnAppear, "the composer does not take focus as it reaches the window mid-slide")
        m.pageTakesInputChanged(true)
        #expect(m.composerFocusRequest == before + 1, "the page rests: the composer takes the focus it was asked for")
        #expect(m.composerFocusesOnAppear)
        // Taking input again later, with no focus waiting, asks for nothing.
        m.composerFocusOnAppear = false
        m.pageTakesInputChanged(false)
        m.pageTakesInputChanged(true)
        #expect(m.composerFocusRequest == before + 1)
    }

    /// Outside a tab page (or on a page that takes input) a focus is taken at once, as before.
    @Test func aFocusOnARestingPageIsTakenAtOnce() {
        let m = model()
        let before = m.composerFocusRequest
        m.focusComposer()
        #expect(m.composerFocusRequest == before + 1)
        #expect(m.composerFocusesOnAppear)
        #expect(TerminalModel.takesWaitingFocus(wasTakingInput: false, takesInput: true, focusWaits: true))
        #expect(!TerminalModel.takesWaitingFocus(wasTakingInput: nil, takesInput: true, focusWaits: true),
                "a page built resting took the focus as its composer reached the window")
        #expect(!TerminalModel.takesWaitingFocus(wasTakingInput: false, takesInput: true, focusWaits: false))
    }

    /// The placeholder a takeover replaces hands its waiting focus to the live composer: the
    /// placeholder's page, held over the new one until it draws, does not take it too.
    @Test func aWaitingFocusMovesToTheReplacingComposer() {
        let before = model()
        before.pageTakesInputChanged(false)
        before.focusComposer()
        let after = model()
        after.adoptComposer(from: before)
        #expect(!before.composerFocusOnAppear)
        #expect(after.composerFocusOnAppear)
    }

    /// The screen of an attached terminal is on the page once its replay is placed or its output
    /// drawn; until then (and while not attached) it is not.
    @Test func showsLiveScreenOnceAttachedAndPlaced() {
        // A stub session reports attached from the start (TerminalSession's default): begin connecting.
        let m = model()
        m.ingest(.connection(.connecting(mac: "cosmic")))
        m.mirrorPlaced()
        #expect(!m.showsLiveScreen, "nothing of the Mac's is on a page not attached")
        m.ingest(.connection(.attached))
        #expect(!m.showsLiveScreen)
        m.mirrorPlaced()
        #expect(m.showsLiveScreen)
        let drawn = model()
        drawn.ingest(.connection(.connecting(mac: "cosmic")))
        drawn.ingest(.connection(.attached))
        drawn.liveOutputDrawn()
        #expect(drawn.showsLiveScreen)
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
