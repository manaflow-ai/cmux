import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextSidebar
import Foundation
import Testing

/// Cmd-N, Cmd-W, Cmd-N from a member of a group. The close takes the first create before its row is listed
/// (`WorkspaceLanes.closeNewestCreate`): its row goes, and the window goes on showing that workspace until the close
/// lands. The next Cmd-N's rule named it as the current workspace, a workspace no row lists, so its row was drawn at
/// the top of the list, above the group's header, and every Cmd-N after it stacked there (each one's current was the
/// last stand-in, loose too) until the creates were placed and their rows jumped into the group as one block.
/// A create a close took stands for the row it was itself placed by: the next row draws where it will rest.
@MainActor @Suite(.serialized)
struct CmdNAfterTakenCreateTests {
    static let group = WorkspaceGroupID(rawValue: "g-alpha")

    /// Group "alpha" (`a-one`, `a-two`), then the loose `z-loose`.
    static func tree(_ keys: [String]) -> DaemonTree {
        var value = PlacementStaleRowsTests.tree(keys, personal: keys)
        guard var state = value.personal else { return value }
        state.groups = [WorkspaceGroupSnapshot(id: group, name: "alpha", profile: .defaultProfile)]
        state.workspaces = state.workspaces.map { row in
            var row = row
            if row.workspaceKey.rawValue.hasPrefix("a-") { row.group = group }
            return row
        }
        value.personal = state
        return value
    }

    @Test(arguments: NewWorkspacePlacement.allCases)
    func theNextRowDrawsInTheGroupOfTheCreateTheCloseTook(_ placement: NewWorkspacePlacement) throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let identity = try PlacementStaleRowsTests.identity(mixedOrder: false)
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let keys = ["a-one", "a-two", "z-loose"]
        store.apply(snapshot: Self.tree(keys))
        let windows = services.windows
        windows.ordersWindowsIn = false
        let controller = try #require(windows.openWindow(workspaces: keys))
        let sidebar = controller.sidebar
        sidebar.resync()
        let window = controller.state.id
        let machine = CmuxNextSidebar.MachineID(services.machines.local.machineID)
        defer {
            for id in ["n-taken", "n-next"] { windows.forgetCreate(id) }
            controller.teardown(); controller.window?.close()
        }
        controller.state.workspaceID = "a-two"
        try #require(Self.group(of: "a-two", in: sidebar.model.sections) == Self.group.rawValue, "the fixture: a-two is in the group")

        // The first Cmd-N: its rule, its placement and its row, and the window shows it from the press.
        var first = NewWorkspacePlacements.rule(for: window, in: windows)
        first.placement = placement
        try #require(first.current == "a-two")
        NewWorkspacePlacements.expect("n-taken", in: window, byDefault: first, windows: windows)
        PendingWorkspaceRows.shared.add(creating: "n-taken", window: window, machine: machine, name: "n-taken", opensPage: true, slot: nil, byDefault: first)
        controller.state.workspaceID = "n-taken"
        // Cmd-W takes it before the window lists it: its row goes (`closeWorkspace`'s `taken`); the window still shows it.
        PendingWorkspaceRows.shared.remove("n-taken")

        // The second Cmd-N.
        var next = NewWorkspacePlacements.rule(for: window, in: windows)
        next.placement = placement
        #expect(next.current == "a-two", "the rule names the workspace the close took, which no row lists")
        let row = PendingWorkspaceRow(id: "n-next", window: window, machine: machine,
                                      face: SidebarMapping.shared.creatingRow(id: "n-next", machine: machine, name: "n-next", opensPage: true),
                                      slot: nil, byDefault: next)
        let drawn = PendingWorkspaceRow.adding([row], to: sidebar.model.sections, home: nil, catchingUp: false)
        #expect(Self.group(of: "n-next", in: drawn) == Self.group.rawValue, "\(placement): the new row is drawn outside the group: \(Self.order(drawn))")
        let members = Self.members(drawn)
        switch placement {
        case .top: #expect(members.first == "n-next", "\(members)")
        case .afterCurrent: #expect(members == ["a-one", "a-two", "n-next"], "\(members)")
        case .bottom: #expect(members.last == "n-next", "\(members)")
        }
    }

    /// A create the close did not take keeps its own row as the next one's anchor (rapid Cmd-N): nothing is read through it.
    @Test func aCreateStillShowingItsRowStaysTheCurrentOne() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let identity = try PlacementStaleRowsTests.identity(mixedOrder: false)
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let keys = ["a-one", "a-two", "z-loose"]
        store.apply(snapshot: Self.tree(keys))
        let windows = services.windows
        windows.ordersWindowsIn = false
        let controller = try #require(windows.openWindow(workspaces: keys))
        controller.sidebar.resync()
        let window = controller.state.id
        let machine = CmuxNextSidebar.MachineID(services.machines.local.machineID)
        defer {
            windows.forgetCreate("n-open")
            controller.teardown(); controller.window?.close()
        }
        controller.state.workspaceID = "a-two"
        let first = NewWorkspacePlacements.rule(for: window, in: windows)
        NewWorkspacePlacements.expect("n-open", in: window, byDefault: first, windows: windows)
        PendingWorkspaceRows.shared.add(creating: "n-open", window: window, machine: machine, name: "n-open", opensPage: true, slot: nil, byDefault: first)
        controller.state.workspaceID = "n-open"
        #expect(NewWorkspacePlacements.rule(for: window, in: windows).current == "n-open")
    }

    /// The pure rule: a chain of taken creates is read to its end, and a loop ends.
    @Test func aChainOfTakenCreatesIsReadToItsEnd() {
        let rules: [String: NewWorkspaceDefaultSlot] = [
            "t2": NewWorkspaceDefaultSlot(placement: .top, current: "t1"),
            "t1": NewWorkspaceDefaultSlot(placement: .top, current: "m", currentMachine: "mac"),
            "loop": NewWorkspaceDefaultSlot(placement: .top, current: "loop"),
        ]
        let read = NewWorkspaceDefaultSlot(placement: .afterCurrent, current: "t2").current(through: { rules[$0] })
        #expect(read.current == "m")
        #expect(read.currentMachine == "mac")
        #expect(read.placement == .afterCurrent, "the press's own setting stays")
        #expect(NewWorkspaceDefaultSlot(placement: .top, current: "loop").current(through: { rules[$0] }).current == "loop")
        #expect(NewWorkspaceDefaultSlot(placement: .top, current: "m").current(through: { rules[$0] }).current == "m")
    }

    static func group(of id: String, in sections: [CmuxNextSidebar.SidebarSection]) -> String? {
        for section in sections {
            for node in section.nodes {
                if case let .group(value) = node, value.workspaces.contains(where: { $0.id.rawValue == id }) { return value.id.rawValue }
            }
        }
        return nil
    }

    static func members(_ sections: [CmuxNextSidebar.SidebarSection]) -> [String] {
        sections.flatMap(\.nodes).compactMap { node -> [String]? in
            if case let .group(value) = node, value.id.rawValue == group.rawValue { return value.workspaces.map(\.id.rawValue) }
            return nil
        }.first ?? []
    }

    static func order(_ sections: [CmuxNextSidebar.SidebarSection]) -> [String] {
        sections.flatMap(\.nodes).flatMap { node -> [String] in
            switch node {
            case let .workspace(row): [row.id.rawValue]
            case let .group(value): ["[\(value.id.rawValue)"] + value.workspaces.map(\.id.rawValue) + ["]"]
            case .item: []
            }
        }
    }
}
