@testable import CmuxNextControl
import Testing

/// `workspace.changed`: a client that draws a list of workspaces hears that what it shows changed, and nothing else.
@Suite struct ControlWorkspaceEventsTests {
    private func topology(shown: String = "a", unread: Int = 0, tabTitle: String = "zsh", agent: String? = nil) -> ControlTopology {
        var tab = ControlTabInfo(id: "tab", surface: "1", kind: "terminal", title: tabTitle)
        tab.agentState = agent
        let screen = ControlScreenInfo(id: "screen", handle: "1", panes: [ControlPaneInfo(id: "pane", handle: "1", tabs: [tab])])
        var topology = ControlTopology()
        topology.windows = [ControlWindowInfo(id: "w1", workspaceID: shown, workspaceIDs: ["a", "b"], isKey: true, isVisible: true, focusedPaneID: nil)]
        topology.workspaces = [ControlWorkspaceInfo(id: "a", handle: "1", name: "Alpha", unreadCount: unread, screens: [screen]),
                               ControlWorkspaceInfo(id: "b", handle: "2", name: "Beta")]
        return topology
    }

    @Test func aFollowerHearsEachChangeAListShowsOnce() async {
        let bus = ControlEventBus()
        var events = ControlWorkspaceEvents()
        let subscription = bus.subscribe(after: nil, names: [], categories: ["workspace"])
        // The first publish after it follows (it may have read before that change), then only what a list shows.
        for next in [topology(), topology(), topology(tabTitle: "vim"), topology(shown: "b"), topology(shown: "b", unread: 2),
                     topology(shown: "b", unread: 2, agent: "working")] {
            events.published(next, on: bus)
        }
        subscription.cancel()
        var names: [String] = []
        for await event in subscription.events { names.append(event["name"]?.stringValue ?? "") }
        #expect(names == Array(repeating: "workspace.changed", count: 4))
    }

    @Test func withNoFollowerNothingIsPublishedAndNothingIsKeptForReplay() {
        let bus = ControlEventBus()
        var events = ControlWorkspaceEvents()
        events.published(topology(), on: bus)
        let other = bus.subscribe(after: nil, names: [], categories: ["agent"])
        events.published(topology(shown: "b"), on: bus)
        #expect(bus.latestSequence == 0)
        let follower = bus.subscribe(after: nil, names: [], categories: ["workspace"])
        events.published(topology(), on: bus)
        #expect(bus.latestSequence == 1)
        #expect(bus.subscribe(after: 0, names: [], categories: []).replay.isEmpty)
        other.cancel()
        follower.cancel()
    }
}
