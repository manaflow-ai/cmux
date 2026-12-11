import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextWakeups
import Foundation
import Testing

/// A new chat that has a seed (New Agent Chat's folder, a draft, a prompt) built a page of its own, which loaded,
/// answered its handshake and connected cold (about 570 ms to its first frame at 30 workspaces, 2026-12-07), while
/// the prewarmed, connected New Tab page waited for the next Cmd-T: a chat gets its seed with its page's handshake,
/// and the spare's handshake was past. Such a tab now adopts that page, and the page gets the seed after its
/// handshake, in one event (AgentPaneSeedAdopter). What the pane shows is what a new chat's own page shows: its
/// loading state until the page drew the chat.
@MainActor @Suite(.serialized)
struct SeedSpareAdoptionTests {
    static let thisMac = SpareSessionAdoptionTests.thisMac

    /// A new chat's tab: this Mac's, with no session yet.
    static let newChat = AgentSessionRef(host: thisMac, hostName: "This Mac", session: nil, harness: nil)

    /// The page's scripts, as events a test waits for (no test polls).
    @MainActor final class Scripts {
        private(set) var all: [String] = []
        private var waiter: CheckedContinuation<Void, Never>?
        private var late = false

        func ran(_ script: String) {
            all.append(script)
            wake()
        }

        private func wake() {
            waiter?.resume()
            waiter = nil
        }

        /// The first script that holds `text`: asked now, then after each script. Only a test that fails waits
        /// `limit` on the wall clock.
        func first(holding text: String, within limit: Duration = .seconds(10)) async throws -> String {
            late = false
            let end = DemandTimer(owner: "SeedSpareAdoptionTests.scripts", ledger: WakeupLedger())
            end.schedule(after: limit) { @MainActor [weak self] in
                self?.late = true
                self?.wake()
            }
            while !all.contains(where: { $0.contains(text) }), !late {
                await withCheckedContinuation { waiter = $0 }
            }
            end.cancel()
            return try #require(all.first { $0.contains(text) }, "no script held \(text): \(all)")
        }
    }

    @Test func aNewChatWithASeedAdoptsTheConnectedSpareAndGetsItsSeedAfterTheHandshake() async throws {
        let tabs = SpareSessionAdoptionTests.run(records: ["tab_new": Self.newChat])
        let spare = try await SpareSessionAdoptionTests.connectedSpare(of: tabs)
        var taken = 0
        tabs.takeConnectedSpare = {
            taken += 1
            return spare
        }
        let scripts = Scripts()
        spare.evaluateScript = { scripts.ran($0) }
        tabs.seeds["tab_new"] = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp/seed-spare-project", draft: "look at this",
                                                                  prompt: "fix the test", promptBy: .person, harness: "codex", model: "gpt"))

        let view = try #require(tabs.view(for: "tab_new"))
        #expect(view === spare, "the seeded new chat built a page of its own")
        #expect(taken == 1)
        #expect(tabs.existingView("tab_new") === spare)
        #expect(tabs.seeds["tab_new"] == nil, "the tab's seed stayed in the store")
        #expect(view.model.sessionId == nil, "a new chat has no session yet")
        #expect(view.model.newTab == nil, "the adopted page still counts as a New Tab page")
        #expect(view.model.allowsTabConversion)
        // Until it draws the chat: the pane's loading state, and the page outside the window, as a new chat's own
        // page shows its loading state until it painted.
        #expect(!view.model.hasPainted, "the New Tab page's paint counted as the chat's")
        #expect(view.awaitsFirstPaint)
        #expect(view.showsLoadingState)
        #expect(view.holdsPageAway)
        #expect(view.pageContent.frame.maxX < 0 && view.pageContent.frame.maxY < 0, "\(view.pageContent.frame)")
        // A report of the New Tab screen that was on its way when the tab took the page is no chat's paint.
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["newTabDrawn": true]]))
        #expect(!view.model.hasPainted, "the New Tab screen's late paint report showed the page before it was the chat")
        #expect(view.holdsPageAway)

        // The seed reaches the page after its handshake, in one event, by the handshake's own names.
        let adopt = try await scripts.first(holding: AgentPaneSeedAdopter.event)
        #expect(adopt.contains("\"cwd\":\"/tmp/seed-spare-project\""), "\(adopt)")
        #expect(adopt.contains("\"draft\":\"look at this\""), "\(adopt)")
        #expect(adopt.contains("\"prompt\":\"fix the test\""), "\(adopt)")
        #expect(adopt.contains("\"harness\":\"codex\"") && adopt.contains("\"model\":\"gpt\""), "\(adopt)")
        #expect(adopt.contains("\"newSession\":true"), "\(adopt)")
        // A person's own prompt goes by itself with its single-use ticket, as from a handshake.
        #expect(adopt.contains("\"promptTicket\":{"), "\(adopt)")
        #expect(!adopt.contains("\"newTab\""), "the event told the page it is a New Tab page: \(adopt)")
        #expect(scripts.all.filter { $0.contains(AgentPaneSeedAdopter.event) }.count == 1)
        // A report that still says New Tab was on its way when the event went: it is not the chat's either.
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["newTabDrawn": true]]))
        #expect(!view.model.hasPainted && view.holdsPageAway, "a New Tab report after the seed was handed showed the page")

        // The page drew the chat: it is back in place and the loading state went.
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(view.model.hasPainted)
        #expect(!view.holdsPageAway)
        #expect(view.pageContent.frame.minX >= 0 && view.pageContent.frame.minY >= 0, "\(view.pageContent.frame)")
        // The loading state leaves as it leaves a new chat's own page (it fades over a page that drew no kept tail).
        #expect(view.loadingView.leftFading != nil, "the loading state stayed over the drawn chat")
        #expect(view.model.seedAdoptionPaint.phase == .none)

        // The seed handed its draft and prompt out once: a page that loads again gets the folder, never those.
        let reload = await view.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        let value = try #require(reload["value"] as? [String: Any], "\(reload)")
        #expect(value["draft"] == nil && value["prompt"] == nil && value["promptTicket"] == nil, "\(value)")
        #expect(value["newTab"] == nil, "the adopted page loaded again as a New Tab page")
    }

    /// Each exclusion keeps the tab's own page, with its seed for that page's handshake, and the spare stays in the pool.
    @Test func seedsThatNeedTheirOwnHandshakeKeepTheirOwnPage() async throws {
        let tabs = SpareSessionAdoptionTests.run(records: ["tab_outside": Self.newChat, "tab_cloud": Self.newChat, "tab_read": Self.newChat,
                                                           "tab_wake": Self.newChat])
        let spare = try await SpareSessionAdoptionTests.connectedSpare(of: tabs)
        var taken = 0
        tabs.takeConnectedSpare = {
            taken += 1
            return spare
        }
        // An outside chat to resume, a Cloud pick and a seed read from another tab ride on the page's own handshake.
        tabs.seeds["tab_outside"] = AgentPaneSeedSource(AgentPaneSeed(adopt: AgentPaneAdopt(harness: "claude", agentSessionId: "outside-1")))
        tabs.seeds["tab_cloud"] = AgentPaneSeedSource(AgentPaneSeed(picksCloud: true))
        tabs.seeds["tab_read"] = AgentPaneSeedSource { AgentPaneSeed(cwd: "/tmp/seed-spare-project") }
        // A composer kept from a hibernated page reaches the page with its handshake.
        tabs.seeds["tab_wake"] = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp/seed-spare-project"))
        tabs.wakeStates["tab_wake"] = AgentPaneWakeState(shell: true, shellText: "make")
        for tab in ["tab_outside", "tab_cloud", "tab_read", "tab_wake"] {
            let view = try #require(tabs.view(for: tab), "\(tab)")
            #expect(view !== spare, "\(tab) took the spare")
            #expect(view.model.seed != nil, "\(tab)'s own page lost its seed")
        }
        #expect(taken == 0, "an excluded new chat asked for the spare")
        #expect(spare.model.newTab != nil && spare.model.seedAdoptionPaint.phase == .none)
    }

    /// A spare that is no untouched New Tab page any more refuses: the tab builds its own page with the same seed,
    /// and the spare goes back to the pool.
    @Test func aSpareThatRefusesLeavesTheSeedForTheTabsOwnPage() async throws {
        let tabs = SpareSessionAdoptionTests.run(records: ["tab_new": Self.newChat])
        let spare = try #require(tabs.makeSpare(AgentPaneNewTab(kind: .agent))) // no handshake yet
        tabs.takeConnectedSpare = { spare }
        var recycled: [AgentPaneView] = []
        tabs.recycle = { recycled.append($0); return true }
        let seed = AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp/seed-spare-project", draft: "look at this"))
        tabs.seeds["tab_new"] = seed

        let view = try #require(tabs.view(for: "tab_new"))
        #expect(view !== spare)
        #expect(view.model.seed === seed, "the tab's own page did not get the seed the spare refused")
        #expect(recycled.count == 1 && recycled.first === spare)
        #expect(spare.model.newTab != nil && spare.model.seed == nil && spare.model.seedAdoptionPaint.phase == .none)
        // Its own handshake carries the draft: the refusal took nothing from the seed.
        let ready = await view.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        let value = try #require(ready["value"] as? [String: Any], "\(ready)")
        #expect(value["draft"] as? String == "look at this", "\(value)")
    }
}
