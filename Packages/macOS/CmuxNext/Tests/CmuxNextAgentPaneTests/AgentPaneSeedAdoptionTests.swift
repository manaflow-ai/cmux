@testable import CmuxNextAgentPane
import Testing

/// Which parked page a chat's open takes, which new chat's tab adopts the pool's connected page with its seed, and
/// which of that page's paint reports are still its New Tab screen's (AgentPaneSeedAdopter; CmuxNextApp's
/// SeedSpareAdoptionTests drive the tab store end to end).
@Suite
struct AgentPaneSeedAdoptionTests {
    /// A chat's open takes the oldest page that is connected, also when a younger one that still connects is parked
    /// too; with none connected it takes none and both stay. Before, the open asked only the next page to hand out.
    @Test func aChatsOpenTakesTheOldestPageThatServesIt() {
        var slot = AgentPaneSpareSlot<String>(capacity: 2)
        slot.parked("connecting")
        slot.parked("connected")
        #expect(slot.take(serving: { $0 == "connected" }) == "connected")
        #expect(slot.all == ["connecting"], "the page that still connects left the pool with the chat's")
        #expect(slot.take(serving: { $0 == "connected" }) == nil)
        #expect(slot.all == ["connecting"])

        // Of two that serve: one at the pane's size first, else the oldest.
        slot.parked("second")
        #expect(slot.take(serving: { _ in true }, preferring: { $0 == "second" }) == "second")
        slot.parked("third")
        #expect(slot.take(serving: { _ in true }, preferring: { $0 == "none" }) == "connecting")
        #expect(slot.all == ["third"])
    }

    /// Which new chat's tab adopts the connected page with its seed (AgentPaneSeedSpareAdoption).
    @Test func whichNewChatAdoptsThePageWithItsSeed() {
        func adopts(thisMac: Bool = true, session: String? = nil, newTabPage: Bool = false, seed: Bool = true,
                    wake: Bool = false, revealsTurn: Bool = false) -> Bool {
            AgentPaneSeedSpareAdoption(thisMac: thisMac, session: session, newTabPage: newTabPage, seedHandsAfterHandshake: seed,
                                       wake: wake, revealsTurn: revealsTurn).adopts
        }
        #expect(adopts())
        #expect(adopts(session: ""))
        #expect(!adopts(thisMac: false), "another machine's chat, or a Chief home's, took this Mac's page")
        #expect(!adopts(session: "s-1"), "an existing chat is the session adoption's")
        #expect(!adopts(newTabPage: true), "a New Tab page takes the spare by its own path")
        #expect(!adopts(seed: false))
        #expect(!adopts(wake: true), "a kept composer reaches the page with its handshake")
        #expect(!adopts(revealsTurn: true))
    }

    /// Which paint reports of an adopted page are still its New Tab screen's (AgentPaneSeedAdoptionPaint).
    @Test func anAdoptedPagesNewTabPaintReportsAreNotTheChats() {
        var paint = AgentPaneSeedAdoptionPaint()
        // `ignores` changes the watch, so each answer is read before it is expected.
        func ignored(_ newTabDrawn: Bool?) -> Bool { paint.ignores(newTabDrawn: newTabDrawn) }
        // No adoption: every report counts.
        let (none, noneNewTab) = (ignored(nil), ignored(true))
        #expect(!none && !noneNewTab)
        // Until the seed was handed, no report is the chat's.
        paint.phase = .pending
        let (pending, pendingNewTab) = (ignored(nil), ignored(true))
        #expect(pending && pendingNewTab)
        // Handed: a report that says New Tab was on its way; the first without it is the chat's and ends the watch.
        paint.phase = .handed
        let (drawn, notDrawn, chat) = (ignored(true), ignored(false), ignored(nil))
        #expect(drawn && notDrawn, "a New Tab report after the seed was handed counted as the chat's")
        #expect(!chat, "the chat's own report was ignored")
        #expect(paint.phase == .none)
    }

    /// Which seeds a page that answered its handshake already can take (AgentPaneSeedSource.handsAfterHandshake).
    @MainActor @Test func whichSeedsALoadedPageCanTake() {
        func hands(_ seed: AgentPaneSeed) -> Bool { AgentPaneSeedSource(seed).handsAfterHandshake }
        #expect(hands(AgentPaneSeed(cwd: "/tmp/project")))
        #expect(hands(AgentPaneSeed(cwd: "/tmp/project", draft: "look", prompt: "fix it", promptBy: .person, harness: "codex", model: "gpt")))
        #expect(hands(AgentPaneSeed()))
        // What only a handshake carries or starts keeps the chat on its own page.
        #expect(!hands(AgentPaneSeed(adopt: AgentPaneAdopt(harness: "claude", agentSessionId: "outside"))))
        #expect(!hands(AgentPaneSeed(host: "peer-1")))
        #expect(!hands(AgentPaneSeed(pastChat: "claude:1")))
        #expect(!hands(AgentPaneSeed(showsHarnesses: true)))
        #expect(!hands(AgentPaneSeed(picksCloud: true)))
        #expect(!hands(AgentPaneSeed(mode: "plan")))
        #expect(!hands(AgentPaneSeed(revealTurn: "turn-1")))
        // A seed still to be read (another tab's selection) is not known yet.
        #expect(!AgentPaneSeedSource { AgentPaneSeed(cwd: "/tmp/project") }.handsAfterHandshake)
        let forWorkspace = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp/project"))
        forWorkspace.workspaceContext = true
        #expect(!forWorkspace.handsAfterHandshake)
    }
}
