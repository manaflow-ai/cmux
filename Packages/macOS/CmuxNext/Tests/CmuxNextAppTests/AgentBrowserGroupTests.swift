@testable import CmuxNextApp
import CmuxNextBrowserHost
import CmuxNextDaemon
import Testing

@MainActor @Suite struct AgentBrowserGroupTests {
    typealias Owner = AgentBrowserGroups.Owner
    typealias Group = AgentBrowserGroups.Group

    @Test func groupingWaitsForTheBrowserToLeaveADockOrChat() {
        #expect(!AgentBrowserGroups.isPlaced(in: nil, awayFrom: nil))
        #expect(!AgentBrowserGroups.isPlaced(in: "dock", awayFrom: "dock"))
        #expect(!AgentBrowserGroups.isPlaced(in: nil, awayFrom: "dock"))
        #expect(AgentBrowserGroups.isPlaced(in: "right", awayFrom: "dock"))
        // When only the chat moves left, the original pane is the final one.
        #expect(AgentBrowserGroups.isPlaced(in: "original", awayFrom: nil))
    }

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
        #expect(Owner(source: "chat", session: "a", label: " \u{202e} ") == nil)
        #expect(owner.name == other.name)
        #expect(owner.key != other.key)
        #expect(owner.color == Owner(source: "repl", session: "a", label: "Renamed")?.color)
        #expect(Owner(source: "chat", session: "", label: "x") == nil)
        #expect(Owner(source: "chat", session: "a", label: String(repeating: "x", count: 90))?.name.count == 48)
    }

    @Test func aNewAppRecoversOnlyTheMatchingGroupInTheOriginalPane() throws {
        let owner = try #require(Owner(source: "repl", session: "a", label: "Review"))
        let id = Group.makeID(owner: owner, pane: "pane_a")
        let group = Group(id: id, name: owner.name, color: owner.color)
        let other = try #require(Owner(source: "repl", session: "i", label: "Review"))
        #expect(other.color == owner.color)
        let renamedAgent = try #require(Owner(source: "repl", session: "a", label: "New label"))
        let personal = Group(id: "tgrp_00000000000000000000000000000000", name: owner.name, color: owner.color)
        // Same wire fixture as group_icon_raw_tests.rs. Keep old IDs readable.
        let fixture = Group(id: "tgrp_34567890abcdef12164da59d95fe9188", name: "Review", color: "orange")
        #expect(fixture.belongs(to: owner, pane: "pane_a"))
        #expect(id.rawValue.count == 37)
        #expect(id != Group.makeID(owner: owner, pane: "pane_a"))
        #expect(!personal.belongs(to: owner, pane: "pane_a"))
        #expect(!group.belongs(to: other, pane: "pane_a"))
        #expect(!group.belongs(to: owner, pane: "pane_b"))
        let fresh = AgentBrowserGroups.Lane()
        #expect(fresh.destination(for: renamedAgent, pane: "pane_a", live: [personal, group]) == id)
        #expect(fresh.destination(for: owner, pane: "pane_b", live: [group]) == nil)
        #expect(AgentBrowserGroups.Lane().destination(for: owner, pane: nil, live: [group]) == nil)
    }

    @Test func editingOrSavingTheGroupRetiresItEvenForTheOriginalApp() throws {
        let owner = try #require(Owner(source: "chat", session: "a", label: "Build"))
        let id = Group.makeID(owner: owner, pane: "pane_a")
        for edited in [
            Group(id: id, name: "Personal", color: owner.color),
            Group(id: id, name: owner.name, color: "grey"),
            Group(id: id, name: owner.name, color: owner.color, customized: true),
        ] {
            let lane = AgentBrowserGroups.Lane()
            let original = Group(id: id, name: owner.name, color: owner.color)
            #expect(lane.destination(for: owner, pane: "pane_a", live: [original]) == id)
            #expect(lane.destination(for: owner, pane: "pane_a", live: [edited]) == nil)
            #expect(AgentBrowserGroups.Lane().destination(for: owner, pane: "pane_a", live: [edited]) == nil)
            #expect(!lane.eligible(pinned: false, current: id, newTab: true, owner: owner))
        }
    }

    @Test func twoSimultaneousOpensSeeOneCreationAndDifferentPanesStaySeparate() async throws {
        let lane = AgentBrowserGroups.Lane()
        let owner = try #require(Owner(source: "repl", session: "a", label: "Build"))
        let other = try #require(Owner(source: "repl", session: "b", label: "Build"))
        let id: TabGroupID = "tgrp_a"
        let live = [Group(id: id, name: owner.name, color: owner.color)]
        lane.enqueue {
            await Task.yield()
            lane.remember(id, for: owner)
        }
        let second = lane.enqueue {
            #expect(lane.destination(for: owner, pane: nil, live: live) == id)
            #expect(lane.destination(for: other, pane: nil, live: live) == nil)
        }
        await second.value
        #expect(AgentBrowserGroups.Lane().destination(for: owner, pane: nil, live: live) == nil)
        #expect(lane.eligible(pinned: false, current: nil, newTab: true, owner: owner))
        #expect(!lane.eligible(pinned: false, current: id, newTab: true, owner: owner))
        #expect(lane.eligible(pinned: false, current: id, newTab: true, owner: other))
        #expect(!lane.eligible(pinned: false, current: id, newTab: false, owner: other))
        #expect(!lane.eligible(pinned: false, current: "personal", newTab: true, owner: other))
        #expect(!lane.eligible(pinned: true, current: nil, newTab: true, owner: owner))
        #expect(lane.destination(for: owner, pane: nil, live: []) == nil)
    }
}
