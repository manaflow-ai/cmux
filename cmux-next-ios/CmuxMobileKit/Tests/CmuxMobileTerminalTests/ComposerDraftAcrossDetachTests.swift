#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Tim, 2026-12 (Discord): after a detach, a native toast said what was in the message box was not
/// sent, and the draft was gone after he left the thread and came back. The phone's own
/// "[Detached: …]" line reached the page as output while the terminal was detached; the page took
/// bytes for "attached", so a Send kept no copy of the message, the detached session dropped its
/// keys 10 s later, and nothing came back. A session that reports its link state is now the only
/// word on it, and the draft is kept across a detach, a reattach, and leaving and coming back.
@MainActor
@Suite struct ComposerDraftAcrossDetachTests {
    typealias StubSession = ComposerDraftCarryTests.StubSession

    func model() -> TerminalModel {
        TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "codex")
    }

    /// Tim's sequence: detached, a stray byte, Send, the keys dropped: the message comes back.
    @Test func aSendWhileDetachedComesBackWhenItsKeysAreDropped() {
        let page = model()
        page.ingest(.connection(.attached))
        page.ingest(.connection(.reattaching(mac: "Studio")))
        // Bytes while detached (the old "[Detached]" line was one) do not make the page attached.
        page.ingest(.output(Data("x".utf8)))
        #expect(page.connectionState == .reattaching(mac: "Studio"), "bytes are not the link's word")
        page.composerText = "reply to codex"
        page.send()
        #expect(page.composerText.isEmpty)
        #expect(page.draftToKeep == "reply to codex", "a send the Mac does not have yet is still the draft")
        page.ingest(.inputNotSent(bytes: 14))
        #expect(page.composerText == "reply to codex", "the message is back in the composer, not lost")
        #expect(page.composerNotice == TerminalConnectionState.inputNotSentNotice)
    }

    /// The reattach delivers it: then it is sent, and the draft is empty.
    @Test func aSendWhileDetachedGoesOnceAttachedAgain() {
        let page = model()
        page.ingest(.connection(.reattaching(mac: "Studio")))
        page.composerText = "reply"
        page.send()
        page.ingest(.connection(.attached))
        #expect(page.draftToKeep.isEmpty)
        #expect(page.composerText.isEmpty)
        #expect(page.composerNotice == nil)
    }

    /// Leaving the thread while detached (the page's host is let go) and coming back: the new page
    /// restores what the old one kept, typed or sent and not yet on the Mac.
    @Test(arguments: [false, true])
    func theDraftSurvivesLeavingAndComingBackWhileDetached(sent: Bool) {
        var disk = ""
        let before = model()
        before.onDraftChange = { [weak before] in disk = before?.draftToKeep ?? "" }
        before.ingest(.connection(.attached))
        before.ingest(.connection(.reattaching(mac: "Studio")))
        before.composerText = "half a reply"
        if sent { before.send() }
        #expect(disk == "half a reply")
        // Left and back: a new page for the tab, from disk (a cooled host) ...
        let after = model()
        after.restoreDraft(disk)
        #expect(after.composerText == "half a reply")
        // ... or from the old page (a rebuilt host).
        let rebuilt = model()
        rebuilt.adoptComposer(from: before)
        #expect(rebuilt.composerText == "half a reply")
    }

    /// An unsent draft rides out a detach and the reattach untouched.
    @Test func anUnsentDraftRidesOutADetachAndReattach() {
        let page = model()
        page.ingest(.connection(.attached))
        page.composerText = "still typing"
        page.ingest(.connection(.disconnected(line: "Disconnected by Tim's iPad")))
        page.ingest(.connection(.reattaching(mac: "Studio")))
        page.ingest(.connection(.attached))
        #expect(page.composerText == "still typing")
        #expect(page.draftToKeep == "still typing")
    }

    /// A session that never says its link state (a mock shell) is still attached by its bytes.
    @Test func bytesStillAttachASessionThatNeverSaysItsState() {
        let page = model()
        page.ingest(.output(Data("$ ".utf8)))
        #expect(page.connectionState == .attached)
    }
}
#endif
