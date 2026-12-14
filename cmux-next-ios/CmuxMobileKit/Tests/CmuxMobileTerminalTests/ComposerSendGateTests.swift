import Testing
@testable import CmuxMobileTerminal

/// termfix-r13 D5 (T-INPUT-17): with the Mac down, Send keeps the command in
/// the composer, marked unsent, instead of clearing it into a queue that
/// ran it 15 minutes later.
@Suite struct ComposerSendGateTests {
    @Test func sendGoesOnlyToAnAttachedTerminal() {
        #expect(TerminalConnectionState.attached.composerNotSentNotice == nil)
        #expect(TerminalConnectionState.offline(mac: "mini").composerNotSentNotice
            == "Not sent: mini is offline. Send again when it's back.")
        // A reattach (a blip) is not refused: the send waits in the session's bounded hold.
        #expect(TerminalConnectionState.reattaching(mac: "mini").composerNotSentNotice == nil)
        // A first attach: sent through the session's short hold, not refused.
        #expect(TerminalConnectionState.connecting(mac: nil).composerNotSentNotice == nil)
    }

    @Test func droppedKeysAreSaidOnce() {
        #expect(TerminalConnectionState.inputNotSentNotice == "Keys typed while your Mac was unreachable were not sent.")
        // An offline state is not attached, and its card says so without a spinner.
        #expect(!TerminalConnectionState.offline(mac: nil).isAttached)
        #expect(TerminalConnectionState.offline(mac: nil).label == "Your Mac is offline")
        #expect(!TerminalConnectionState.offline(mac: nil).showsProgress)
        #expect(TerminalConnectionState.reattaching(mac: nil).showsProgress)
    }

    /// Aziz, 2026-12-12: the notice sat over a terminal that had been working for 6 minutes.
    /// It is true until the terminal answers the person's next key; after that it reads as
    /// "still broken".
    @Test func theDroppedKeysNoticeGoesOnceTypedKeysArrive() {
        let hold = TerminalConnectionState.inputNotSentNoticeHold
        #expect(TerminalConnectionState.noticeAfterInputSent(TerminalConnectionState.inputNotSentNotice, shownFor: hold) == nil)
        // Not before it could be read (pair run L2: the key after a dropped one took it down at once).
        #expect(TerminalConnectionState.noticeAfterInputSent(TerminalConnectionState.inputNotSentNotice, shownFor: hold - 0.1)
            == TerminalConnectionState.inputNotSentNotice)
        #expect(hold >= 5, "long enough to read one line")
        // Nothing said: nothing to clear.
        #expect(TerminalConnectionState.noticeAfterInputSent(nil, shownFor: hold) == nil)
        // A composer send that did not go is about the composer's own text: typing into the
        // terminal does not take it back.
        let composer = TerminalConnectionState.composerSendNotSentNotice
        #expect(TerminalConnectionState.noticeAfterInputSent(composer, shownFor: hold) == composer)
        let offline = TerminalConnectionState.offline(mac: "mini").composerNotSentNotice
        #expect(TerminalConnectionState.noticeAfterInputSent(offline, shownFor: hold) == offline)
    }
}

#if os(iOS)
import CmuxMobileArtifacts
import Foundation

/// A composer send over a blip goes into the session's hold; when the hold drops it (a real
/// outage), the text comes back to the composer with the notice, so nothing typed is lost.
@MainActor
@Suite struct ComposerHeldSendTests {
    @MainActor
    final class StubSession: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    @Test func aSendDroppedAfterABlipComesBackToTheComposer() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "held")
        model.ingest(.connection(.reattaching(mac: "mini")))
        model.composerText = "make test"
        model.send()
        #expect(model.composerText.isEmpty)
        #expect(model.composerNotice == nil, "a blip says nothing")
        model.ingest(.inputNotSent(bytes: 10))
        #expect(model.composerText == "make test")
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
    }

    /// The notice outlives the link's return (the person must still learn keys were lost) and
    /// goes when the next key typed into this terminal reaches the Mac.
    @Test func theDroppedKeysNoticeStaysUntilATypedKeyArrives() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "a")
        let other = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "b")
        var now: TimeInterval = 500
        for terminal in [model, other] {
            terminal.noticeNow = { now }
            terminal.ingest(.connection(.attached))
            terminal.ingest(.connection(.reattaching(mac: "mini")))
            terminal.ingest(.inputNotSent(bytes: 2))
            #expect(terminal.composerNotice == TerminalConnectionState.inputNotSentNotice)
        }
        // The link is back and the program prints: still said.
        model.ingest(.connection(.attached))
        model.ingest(.output(Data("$ ".utf8)))
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
        // Another terminal's key arrives: this one's notice stays.
        now += TerminalConnectionState.inputNotSentNoticeHold
        other.ingest(.connection(.attached))
        other.ingest(.inputSent(bytes: 1))
        #expect(other.composerNotice == nil)
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
        // This terminal's next key arrives: gone.
        model.ingest(.inputSent(bytes: 1))
        #expect(model.composerNotice == nil)
        // Keys lost again: said again.
        model.ingest(.connection(.reattaching(mac: "mini")))
        model.ingest(.inputNotSent(bytes: 3))
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
    }

    /// Pair run L2 (2026-12-13): a key was dropped at a daemon restart while the person typed on,
    /// and the next key that arrived took the notice down at once: nobody could read it. It
    /// stays for its hold whatever arrives, and goes when the hold ends if a key arrived.
    @Test func aKeyThatArrivesAtOnceDoesNotTakeTheNoticeDownBeforeItCanBeRead() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "a")
        var now: TimeInterval = 500
        model.noticeNow = { now }
        model.ingest(.connection(.attached))
        model.ingest(.inputNotSent(bytes: 1))
        // The very next key reaches the Mac 50 ms later, and more follow.
        now += 0.05
        model.ingest(.inputSent(bytes: 1))
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice, "gone before it could be read")
        now += 2
        model.ingest(.inputSent(bytes: 1))
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
        // The hold ends: keys arrived meanwhile, so it goes by itself.
        now = 500 + TerminalConnectionState.inputNotSentNoticeHold
        model.inputNotSentNoticeHoldEnded()
        #expect(model.composerNotice == nil)
    }

    /// With no key since, the end of the hold changes nothing: the notice waits for one.
    @Test func theNoticeOutlivesItsHoldWhileNoKeyArrived() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "a")
        var now: TimeInterval = 500
        model.noticeNow = { now }
        model.ingest(.connection(.attached))
        model.ingest(.inputNotSent(bytes: 1))
        now += TerminalConnectionState.inputNotSentNoticeHold + 1
        model.inputNotSentNoticeHoldEnded()
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
        model.ingest(.inputSent(bytes: 1))
        #expect(model.composerNotice == nil)
    }

    /// Keys lost again while the notice is up: its hold starts over.
    @Test func aSecondLossStartsTheHoldAgain() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "a")
        var now: TimeInterval = 500
        model.noticeNow = { now }
        model.ingest(.connection(.attached))
        model.ingest(.inputNotSent(bytes: 1))
        model.ingest(.inputSent(bytes: 1))
        now += TerminalConnectionState.inputNotSentNoticeHold - 1
        model.ingest(.inputNotSent(bytes: 1))
        now += 2
        model.inputNotSentNoticeHoldEnded()
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice, "the second loss was shown for 2 s only")
    }

    @Test func aSendWhileAttachedIsNeverPutBack() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "held")
        model.ingest(.connection(.attached))
        model.composerText = "ls"
        model.send()
        model.ingest(.inputNotSent(bytes: 3))
        #expect(model.composerText.isEmpty)
    }
}
#endif

#if os(iOS)
/// Codex review of #41898 (F3): a refusal that comes inside `send` itself (the hold was full
/// or already dropped) leaves the composer's text where it was.
@MainActor
@Suite struct ComposerRefusedInSendTests {
    @Test func aRefusalDuringSendKeepsTheText() {
        let model = TerminalModel(session: ComposerHeldSendTests.StubSession(), artifactSource: MockArtifactSource(), title: "held")
        model.ingest(.connection(.reattaching(mac: "mini")))
        model.composerText = "make test"
        model.heldComposerSend = ("make test", ProcessInfo.processInfo.systemUptime)
        // What the session says while `send` hands it the text.
        model.ingest(.inputNotSent(bytes: 10))
        #expect(model.composerSendRefused)
        #expect(model.composerText == "make test")
        #expect(model.composerNotice == TerminalConnectionState.inputNotSentNotice)
    }
}
#endif
