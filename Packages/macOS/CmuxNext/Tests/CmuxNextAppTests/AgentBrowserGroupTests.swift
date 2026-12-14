@testable import CmuxNextApp
import CmuxNextBrowserHost
import CmuxNextDaemon
import Testing

@MainActor @Suite struct AgentBrowserGroupTests {
    typealias Owner = AgentBrowserGroups.Owner

    @Test func onlyDrivingAnExistingTabRequestsGrouping() throws {
        var lease = ProviderLease(session: "review", actor: "agent", origin: "mcp", label: "Build", sinceMs: 1, state: "driving")
        let owner = try #require(Owner.driving(lease))
        #expect(owner == Owner(source: "repl", session: "review", label: "Build"))
        #expect(Owner.driving(nil) == nil)
        for state in ["paused", "user_driving", "unknown"] {
            lease.state = state
            #expect(Owner.driving(lease) == nil)
        }
        lease.state = "driving"
        lease.origin = "user"
        #expect(Owner.driving(lease) == nil)
    }

    @Test func aNativeInputRefusalLeavesTheTabAlone() {
        let refused = BrowserNativeInputs.unavailable("no_window")
        #expect(AppBrowserPage.deliveredSession(refused, session: "a") == nil)
        #expect(AppBrowserPage.deliveredSession(BrowserNativeInputs.delivered, session: nil) == nil)
        #expect(AppBrowserPage.deliveredSession(BrowserNativeInputs.delivered, session: "a") == "a")
    }

    @Test func labelsAreDisplayOnly() throws {
        let owner = try #require(Owner(source: "repl", session: "a", label: "  Build\n\u{202e} worker  "))
        let other = try #require(Owner(source: "repl", session: "b", label: "Build worker"))
        #expect(owner.name == "Build worker")
        #expect(owner.name == other.name)
        #expect(owner.key != other.key)
        #expect(owner.color == Owner(source: "repl", session: "a", label: "Renamed")?.color)
        #expect(Owner(source: "chat", session: "", label: "x") == nil)
        #expect(Owner(source: "chat", session: "a", label: String(repeating: "x", count: 90))?.name.count == 48)
    }

    @Test func twoSimultaneousOpensSeeOneCreationAndDifferentPanesStaySeparate() async throws {
        let lane = AgentBrowserGroups.Lane()
        let owner = try #require(Owner(source: "repl", session: "a", label: "Build"))
        let other = try #require(Owner(source: "repl", session: "b", label: "Build"))
        let id: TabGroupID = "tgrp_a"
        lane.enqueue {
            await Task.yield()
            lane.remember(id, for: owner)
        }
        let second = lane.enqueue {
            #expect(lane.destination(for: owner, live: [id]) == id)
            #expect(lane.destination(for: other, live: [id]) == nil)
        }
        await second.value
        #expect(AgentBrowserGroups.Lane().destination(for: owner, live: [id]) == nil)
        #expect(lane.eligible(pinned: false, current: nil, newTab: true, owner: owner))
        #expect(!lane.eligible(pinned: false, current: id, newTab: true, owner: owner))
        #expect(lane.eligible(pinned: false, current: id, newTab: true, owner: other))
        #expect(!lane.eligible(pinned: false, current: id, newTab: false, owner: other))
        #expect(!lane.eligible(pinned: false, current: "personal", newTab: true, owner: other))
        #expect(!lane.eligible(pinned: true, current: nil, newTab: true, owner: owner))
        #expect(lane.destination(for: owner, live: []) == nil)
    }
}
