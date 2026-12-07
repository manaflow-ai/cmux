@testable import CmuxNextAgentPane
import Testing

/// How many prewarmed pages the New Tab spare pool keeps (AgentPaneSpareBound), and which one a chat's open takes.
/// One page was the pool's whole stock: the app's count on a 30-workspace bench run (2026-12-07) was 5 opens that
/// adopted it against 15 that found the pool empty and 27 that found its page still connecting.
@Suite
struct AgentPaneSpareBoundTests {
    @Test func thePoolKeepsTwoPagesOnceItIsInUse() {
        #expect(AgentPaneSpareBound.most == 2)
        #expect(AgentPaneSpareBound(used: true, lowPower: false).pages == 2, "a pool in use keeps one page: the open after an open finds none")
        // A launch loads one page; the second follows the first open.
        #expect(AgentPaneSpareBound(used: false, lowPower: false).pages == 1)
        // Low Power Mode: a chat's open takes no spare there, so the pool keeps its one page for Cmd-T.
        #expect(AgentPaneSpareBound(used: true, lowPower: true).pages == 1)
        #expect(AgentPaneSpareBound(used: false, lowPower: true).pages == 1)
    }

    @Test func aCallersOwnCapacityIsKept() {
        // `debug.new_tab capacity` 1 and tests: one page.
        #expect(AgentPaneSpareBound(used: true, lowPower: false, capacity: 1).pages == 1)
        #expect(AgentPaneSpareBound(used: true, lowPower: false, capacity: 0).pages == 1)
        // Onboarding's prewarm asks for more than the bound, in Low Power Mode too; a launch still loads one.
        #expect(AgentPaneSpareBound(used: true, lowPower: false, capacity: 4).pages == 4)
        #expect(AgentPaneSpareBound(used: true, lowPower: true, capacity: 4).pages == 4)
        #expect(AgentPaneSpareBound(used: false, lowPower: false, capacity: 4).pages == 1)
    }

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
        // No adoption: every report counts.
        #expect(!paint.ignores(newTabDrawn: true) && !paint.ignores(newTabDrawn: nil))
        // Until the seed was handed, no report is the chat's.
        paint.phase = .pending
        #expect(paint.ignores(newTabDrawn: true) && paint.ignores(newTabDrawn: nil))
        // Handed: a report that says New Tab was on its way; the first without it is the chat's and ends the watch.
        paint.phase = .handed
        #expect(paint.ignores(newTabDrawn: true))
        #expect(paint.ignores(newTabDrawn: false))
        #expect(!paint.ignores(newTabDrawn: nil))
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
