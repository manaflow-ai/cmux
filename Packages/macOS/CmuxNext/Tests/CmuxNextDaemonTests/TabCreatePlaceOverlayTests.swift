import Foundation
import Testing
@testable import CmuxNextDaemon

/// Verifies `tab-create-place-v1` wire encoding and `IntentOverlay` placement:
/// new tabs spawn directly in their final strip slot on frame 0 and stay put
/// through echoes, out-of-order replies, tab groups, pinned tabs and rapid
/// `Cmd+T` chains with zero post-create rearrangement.
@MainActor
struct TabCreatePlaceOverlayTests {
    private static let workspace = WorkspaceHandle(rawValue: 1)
    private static let screen = ScreenID(rawValue: 2)
    private static let pane = PaneID(rawValue: 3)
    private static let key = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000009")

    private static func store(tabs: [TabSnapshot], tabGroups: [TabGroupSnapshot] = []) -> DaemonStore {
        let store = DaemonStore()
        let snap = WorkspaceSnapshot(
            id: workspace, key: key, name: "1",
            screens: [ScreenSnapshot(id: screen, active: true, activePane: pane, layout: .leaf(pane),
                                     panes: [PaneSnapshot(id: pane, tabs: tabs, tabGroups: tabGroups)])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [snap]))
        return store
    }

    private static func page() -> TabSnapshot {
        ProvisionalTab().conversation(ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", hostName: nil)))
    }

    private static func tabAdded(surface: SurfaceID, index: Int, sequence: UInt64,
                                 transaction: ClientTransactionID) -> DaemonEventEnvelope {
        DaemonEventEnvelope(
            sequence: sequence,
            event: .tabAdded(TabDelta(
                workspace: workspace, screen: screen, pane: pane, surface: surface, index: index,
                entity: TabSnapshot(surface: surface, kind: .conversation),
                clientTransactionID: transaction
            ))
        )
    }

    private static func encodeRequest(_ request: some DaemonRequest) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: WireCoding.encodeRequest(request, id: 7))
    }

    @Test func wireEncodingMatchesDaemonTabPlaceRequest() throws {
        let tx = ClientTransactionID(rawValue: "tx-create-1")
        let after = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(TabPlace.after(SurfaceID(rawValue: 10))))
        #expect(after == .object(["after": .number(10)]))

        let afterJoining = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(TabPlace.after(SurfaceID(rawValue: 10), joins: true)))
        #expect(afterJoining == .object(["after": .number(10), "joins": .bool(true)]))

        let afterCreation = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(TabPlace.afterCreation(tx)))
        #expect(afterCreation == .object(["after_creation": .string("tx-create-1")]))

        let before = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(TabPlace.before(SurfaceID(rawValue: 11))))
        #expect(before == .object(["before": .number(11)]))

        let start = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(TabPlace.start))
        #expect(start == .object(["start": .bool(true)]))

        // Verify all three daemon create commands serialize `place` and `transaction`.
        var options = SpawnOptions(cwd: "/tmp")
        options.place = .afterCreation(tx)
        options.transaction = ClientTransactionID(rawValue: "tx-create-2")
        let newTabJSON = try Self.encodeRequest(NewTabRequest(pane: Self.pane, options: options))
        if case .object(let fields) = newTabJSON {
            #expect(fields["place"] == .object(["after_creation": .string("tx-create-1")]))
            #expect(fields["transaction"] == .string("tx-create-2"))
        } else {
            Issue.record("expected object payload for NewTabRequest")
        }

        var conv = NewConversationTabRequest(agentSession: AgentSessionRef(host: "install:test", hostName: nil),
                                             pane: Self.pane, transaction: tx)
        conv.place = .after(SurfaceID(rawValue: 10))
        let convJSON = try Self.encodeRequest(conv)
        if case .object(let fields) = convJSON {
            #expect(fields["place"] == .object(["after": .number(10)]))
            #expect(fields["transaction"] == .string("tx-create-1"))
        } else {
            Issue.record("expected object payload for NewConversationTabRequest")
        }

        let browser = NewFrontendBrowserTabRequest(url: "https://example.com", engine: .cef, pane: Self.pane,
                                                   place: .start, transaction: tx)
        let browserJSON = try Self.encodeRequest(browser)
        if case .object(let fields) = browserJSON {
            #expect(fields["place"] == .object(["start": .bool(true)]))
            #expect(fields["transaction"] == .string("tx-create-1"))
        } else {
            Issue.record("expected object payload for NewFrontendBrowserTabRequest")
        }
    }

    @Test func createTabSpawnsAtAfterStartAndGroupRulesWithoutSplittingRuns() throws {
        let group = TabGroupID(rawValue: "g1")
        let pinned = TabSnapshot(surface: SurfaceID(rawValue: 1), pinned: true)
        var gA = TabSnapshot(surface: SurfaceID(rawValue: 2))
        var gB = TabSnapshot(surface: SurfaceID(rawValue: 3))
        gA.tabGroup = group
        gB.tabGroup = group
        let tail = TabSnapshot(surface: SurfaceID(rawValue: 4))
        let groupSnap = TabGroupSnapshot(id: group, name: "G", color: "blue", surfaces: [gA.surface, gB.surface])
        let store = Self.store(tabs: [pinned, gA, gB, tail], tabGroups: [groupSnap])
        let pane = try #require(store.pane(Self.pane))

        // `.start` lands right after pinned tabs (index 1, never index 0).
        let sStart = Self.page()
        let txStart = ClientTransactionID.generate()
        store.intend(.createTab(pane: Self.pane, provisional: sStart, place: .start), transaction: txStart)
        #expect(pane.tabs.map(\.surface) == [pinned.surface, sStart.surface, gA.surface, gB.surface, tail.surface])
        store.rejectIntent(txStart)

        // `.after(gA, joins: false)` skips past the g1 run so it never splits g1.
        let sOutside = Self.page()
        let txOutside = ClientTransactionID.generate()
        store.intend(.createTab(pane: Self.pane, provisional: sOutside, place: .after(gA.surface)), transaction: txOutside)
        #expect(pane.tabs.map(\.surface) == [pinned.surface, gA.surface, gB.surface, sOutside.surface, tail.surface])
        #expect(pane.tabs[3].tabGroup == nil)
        store.rejectIntent(txOutside)

        // `.after(gA, joins: true)` lands right after gA inside g1.
        let sInside = Self.page()
        let txInside = ClientTransactionID.generate()
        store.intend(.createTab(pane: Self.pane, provisional: sInside, place: .after(gA.surface, joins: true)), transaction: txInside)
        #expect(pane.tabs.map(\.surface) == [pinned.surface, gA.surface, sInside.surface, gB.surface, tail.surface])
        #expect(pane.tabs[2].tabGroup == group)
        store.rejectIntent(txInside)

        // `.before(gB, joins: false)` moves to the start of g1 (never splitting g1, never before pinned).
        let sBefore = Self.page()
        let txBefore = ClientTransactionID.generate()
        store.intend(.createTab(pane: Self.pane, provisional: sBefore, place: .before(gB.surface)), transaction: txBefore)
        #expect(pane.tabs.map(\.surface) == [pinned.surface, sBefore.surface, gA.surface, gB.surface, tail.surface])
    }

    @Test func rapidCmdTChainHasZeroIndexJumpsAcrossEchoesAndOutOfOrderCommits() throws {
        let a = SurfaceID(rawValue: 10), b = SurfaceID(rawValue: 11), c = SurfaceID(rawValue: 12)
        let store = Self.store(tabs: [TabSnapshot(surface: a), TabSnapshot(surface: b), TabSnapshot(surface: c)])
        let pane = try #require(store.pane(Self.pane))

        let s1 = Self.page(), s2 = Self.page(), s3 = Self.page(), s4 = Self.page()
        let tx1 = ClientTransactionID.generate(), tx2 = ClientTransactionID.generate()
        let tx3 = ClientTransactionID.generate(), tx4 = ClientTransactionID.generate()

        // 4 rapid Cmd-T presses starting on A: each chains via `after_creation`.
        store.intend(.createTab(pane: Self.pane, provisional: s1, place: .after(a)), transaction: tx1)
        #expect(pane.tabs.map(\.surface) == [a, s1.surface, b, c])
        #expect(store.creations.creationTransaction(ofStandIn: try #require(s1.tabResourceID?.rawValue)) == tx1)

        store.intend(.createTab(pane: Self.pane, provisional: s2, place: .afterCreation(tx1)), transaction: tx2)
        #expect(pane.tabs.map(\.surface) == [a, s1.surface, s2.surface, b, c])

        store.intend(.createTab(pane: Self.pane, provisional: s3, place: .afterCreation(tx2)), transaction: tx3)
        #expect(pane.tabs.map(\.surface) == [a, s1.surface, s2.surface, s3.surface, b, c])

        store.intend(.createTab(pane: Self.pane, provisional: s4, place: .afterCreation(tx3)), transaction: tx4)
        #expect(pane.tabs.map(\.surface) == [a, s1.surface, s2.surface, s3.surface, s4.surface, b, c])

        // tx1 echoes & settles FIRST at index 1 -> R1 replaces S1 in place; S2..S4 stay put!
        let r1 = SurfaceID(rawValue: 101), r2 = SurfaceID(rawValue: 102)
        let r3 = SurfaceID(rawValue: 103), r4 = SurfaceID(rawValue: 104)
        _ = store.apply(batch: [Self.tabAdded(surface: r1, index: 1, sequence: 1, transaction: tx1)])
        #expect(pane.tabs.map(\.surface) == [a, r1, s2.surface, s3.surface, s4.surface, b, c])
        #expect(store.creations.surface(ofCreation: tx1) == r1)

        // tx4 commits OUT OF ORDER before tx2 and tx3 (daemon counts committed tabs before hole 4 = [A, R1] -> index 2).
        _ = store.apply(batch: [Self.tabAdded(surface: r4, index: 2, sequence: 2, transaction: tx4)])
        #expect(pane.tabs.map(\.surface) == [a, r1, s2.surface, s3.surface, r4, b, c])

        // tx2 commits at index 2 -> R2 replaces S2 in place!
        _ = store.apply(batch: [Self.tabAdded(surface: r2, index: 2, sequence: 3, transaction: tx2)])
        #expect(pane.tabs.map(\.surface) == [a, r1, r2, s3.surface, r4, b, c])

        // tx3 commits at index 3 -> final strip [A, R1, R2, R3, R4, B, C] with ZERO jumps at any step!
        _ = store.apply(batch: [Self.tabAdded(surface: r3, index: 3, sequence: 4, transaction: tx3)])
        #expect(pane.tabs.map(\.surface) == [a, r1, r2, r3, r4, b, c])
    }

    @Test func cancellingParentCreationPreservesHoleForChainedChild() throws {
        let a = SurfaceID(rawValue: 10), b = SurfaceID(rawValue: 11)
        let store = Self.store(tabs: [TabSnapshot(surface: a), TabSnapshot(surface: b)])
        let pane = try #require(store.pane(Self.pane))

        let s1 = Self.page(), s2 = Self.page()
        let tx1 = ClientTransactionID.generate(), tx2 = ClientTransactionID.generate()

        store.intend(.createTab(pane: Self.pane, provisional: s1, place: .after(a)), transaction: tx1)
        store.intend(.createTab(pane: Self.pane, provisional: s2, place: .afterCreation(tx1)), transaction: tx2)
        #expect(pane.tabs.map(\.surface) == [a, s1.surface, s2.surface, b])

        // User closes S1 while S2 (chained after tx1) is still underway: S2 stays at index 1 (never jumps to end).
        #expect(store.creations.cancel(tab: try #require(s1.tabResourceID?.rawValue)))
        #expect(pane.tabs.map(\.surface) == [a, s2.surface, b])
    }
}
