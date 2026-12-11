import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A bind's first list draws the Mac's groups. The Mac's order and groups are read one round trip
/// after the list, so before this the first list of every bind came out flat (the daemon's order, no
/// groups) and jumped into groups about a second later (Aziz's TestFlight build, 2026-12-03:
/// IMG_9152 flat, then IMG_9153 grouped).
@MainActor
@Suite struct WorkspaceFirstListGroupsTests {
    /// Whether `tree`'s workspace `one` is in the Mac's group `g1`, folded as the Mac has it.
    static func folded(_ tree: DaemonTree?) -> Bool {
        tree?.workspaces.first.map { $0.group?.id == "g1" && $0.group?.isCollapsed == true } == true
    }
    /// `ReplayDaemonChannel`'s workspace `one` in `folded`.
    static let personal = #"{"ok":true,"data":{"workspaces":[{"session_id":"r","workspace_key":"one","index":0,"group":"g1"}],"groups":[{"id":"g1","name":"Ship","index":0,"top_index":0,"collapsed":true,"color":"blue","profile":"default","pinned":false}],"pins":[],"profiles":[]}}"#

    /// Two rows of registry `r`, and a third the daemon adds later.
    static let pair = Data(#"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"w1","name":"one","resource_id":"ws_1","screens":[]},{"id":2,"key":"w2","name":"two","resource_id":"ws_2","screens":[]}]}}"#.utf8)

    static func row(_ id: String, place: Int, group: MacWorkspaceGroup?, macID: String = "m") -> Workspace {
        var row = Workspace(id: id, macID: macID, title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 0))
        row.sidebarIndex = place
        row.group = group
        return row
    }

    /// Before the arrangement is read, the first list keeps the places and groups the list before it
    /// showed (the cache at launch); a workspace it lacks goes after them, loose. The arrangement
    /// then replaces them.
    @Test func aFirstListBeforeTheArrangementKeepsThePlacesAndGroupsShownBefore() async throws {
        let ship = MacWorkspaceGroup(id: "g1", name: "Ship", color: "blue", isCollapsed: true, topIndex: 1)
        let previous = [Self.row("w2", place: 0, group: nil), Self.row("w1", place: 1, group: ship)]
        let projection = WorkspaceProjection()
        let first = try await projection.reset(snapshot: Self.pair, macID: "m", previous: previous)
        #expect(first.workspaces.map(\.id) == ["w1", "w2"])
        #expect(first.workspaces.map { $0.group?.id } == ["g1", nil], "the first list drew flat")
        #expect(first.workspaces.map(\.sidebarIndex) == [1, 0], "the first list took the daemon's order")
        #expect(first.workspaces[0].group?.isCollapsed == true)

        // A workspace the daemon adds before the arrangement comes goes after them, and the rest keep
        // their groups.
        let added: [String: Any] = ["id": 3, "key": "w3", "name": "three", "resource_id": "ws_3", "screens": []]
        let add = DaemonEvent.delta(DaemonTreeDelta(
            kind: .workspaceAdded, workspace: 3, screen: nil, pane: nil, surface: nil, index: 0,
            entity: try JSONSerialization.data(withJSONObject: added), workspaceRevision: 2, registryID: "r"))
        let grown = try #require(try await projection.apply(add, agents: AgentStates(), activity: [:])).tree
        let byID = Dictionary(uniqueKeysWithValues: grown.workspaces.map { ($0.id, $0) })
        #expect(byID["w1"]?.group?.id == "g1", "a workspace the daemon added dropped the groups")
        #expect(byID["w2"]?.sidebarIndex == 0 && byID["w1"]?.sidebarIndex == 1)
        #expect(byID["w3"].map { $0.group == nil && ($0.sidebarIndex ?? 0) > 1 } == true, "the new row did not go after them, loose")

        // The Mac's arrangement wins once read: w1 now loose and first, w2 in the group.
        let arrangement = SidebarArrangement(
            rows: [.init(session: "r", key: "w1", index: 0), .init(session: "r", key: "w2", index: 1, group: "g1")],
            groups: [MacWorkspaceGroup(id: "g1", name: "Ship", color: "blue", topIndex: 1)])
        let arranged = try #require(await projection.rearrange(arrangement))
        let after = Dictionary(uniqueKeysWithValues: arranged.workspaces.map { ($0.id, $0) })
        #expect(after["w1"]?.group == nil)
        #expect(after["w2"]?.group?.id == "g1")
        #expect(after["w2"]?.group?.isCollapsed == false, "the cache's fold outlived the Mac's arrangement")
    }

    /// Without a list before it (a Mac seen for the first time), the first list is the daemon's
    /// order, as before.
    @Test func aFirstListWithNothingBeforeItIsTheDaemonsOrder() async throws {
        let first = try await WorkspaceProjection().reset(snapshot: Self.pair, macID: "m")
        #expect(first.workspaces.map(\.sidebarIndex) == [0, 1])
        #expect(first.workspaces.allSatisfy { $0.group == nil })
    }

    /// At launch the phone binds with its cached rows: the first list it publishes is grouped as the
    /// cache was, and the Mac's arrangement then wins (here the group was folded on the Mac while
    /// the phone was away). No published list is flat.
    @Test func aLaunchsFirstListDrawsTheCachedGroups() async throws {
        let channel = ReplayDaemonChannel(personalBody: Self.personal)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var published: [DaemonTree] = []
        sync.onTree = { published.append($0) }
        sync.onRows = { tree, _, _ in published.append(tree) }
        let cached = Self.row("one", place: 0, group: MacWorkspaceGroup(id: "g1", name: "Ship", color: "blue", topIndex: 0), macID: "mac")

        await sync.bind(channel, macID: "mac", cached: [cached], owner: MockMacLink())
        let first = try #require(published.first)
        #expect(first.workspaces.first?.group?.id == "g1", "the first list drew flat")
        _ = try await sync.listNow()
        #expect(channel.listPersonalRequests >= 1)
        #expect(Self.folded(sync.tree), "the Mac's arrangement did not win")
        #expect(published.allSatisfy { $0.workspaces.first?.group?.id == "g1" }, "a published list was flat")
        await sync.unbind()
    }

    /// A reconnect to the same Mac (the link came back) draws its first list in the groups the phone
    /// already read from that Mac, before reading them again.
    @Test func aReconnectsFirstListKeepsTheMacsGroups() async throws {
        let line = ReplayDaemonChannel(personalBody: Self.personal)
        defer { line.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var published: [DaemonTree] = []
        sync.onTree = { published.append($0) }
        sync.onRows = { tree, _, _ in published.append(tree) }
        await sync.bind(line, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(Self.folded(sync.tree))

        published.removeAll()
        let again = ReplayDaemonChannel(personalBody: Self.personal)
        defer { again.finish() }
        await sync.bind(again, macID: "mac", owner: MockMacLink())
        let first = try #require(published.first)
        #expect(Self.folded(first), "the reconnect's first list drew flat")
        _ = try await sync.listNow()
        #expect(again.listPersonalRequests >= 1, "the reconnect did not read the arrangement again")
        #expect(published.allSatisfy { Self.folded($0) }, "a published list was flat")
        await sync.unbind()
    }

    /// Another Mac's groups are not this one's: binding a different Mac with nothing cached for it
    /// draws its daemon's order until its own arrangement is read.
    @Test func anotherMacsFirstListDoesNotTakeTheLastMacsGroups() async throws {
        let line = ReplayDaemonChannel(personalBody: Self.personal)
        defer { line.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(line, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(Self.folded(sync.tree))

        var published: [DaemonTree] = []
        sync.onTree = { published.append($0) }
        let other = ReplayDaemonChannel()
        defer { other.finish() }
        await sync.bind(other, macID: "other", owner: MockMacLink())
        let first = try #require(published.first)
        #expect(first.workspaces.first?.group == nil, "another Mac's list took the last Mac's groups")
        await sync.unbind()
    }
}
