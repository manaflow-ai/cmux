import Foundation
import Testing
@testable import CmuxNextDaemon

/// ACTION STAGES (2026-12-07, 30 and 1,500 workspaces): Cmd-N's `cmdN.intend` took 1.8 ms at 30 workspaces and 28 ms
/// at 1,500. `DaemonStore.intend` flattened the whole sidebar again (`recomputeSidebar` reads every workspace) and
/// then compared the workspace set by hashing every workspace's id (`workspaceListMayHaveChanged`), for one workspace
/// that joined. Every daemon batch applied while the Cmd-N waited for its reply did both again: the lift takes the
/// stand-in out of the list and puts it back.
///
/// One workspace that joins or leaves the store's list (the stand-in at the press, lifted and put back around a
/// batch, taken back by a refusal; a daemon's new workspace; a close) costs the store the same at 200 workspaces as at
/// 2,000. Counted, never timed:
///
/// - `sidebarWorkspaceVisits`: workspaces the sidebar flattening read (the one that changed and the neighbors that
///   place it in its section).
/// - `workspaceSetVisits`: workspaces the workspace-set check read (none: the set changes by the id that joined or left).
/// - runs of `onWorkspaceListChanged`, the App's membership pass: one per join or leave, none for a batch that leaves
///   the set as it was.
///
/// Each count also has a bound with no session size in it, so a count that follows the session fails at 200 too. The
/// last test replays a long random run of every such change and compares the sections and the reported set with a
/// whole flattening after each step.
@MainActor @Suite struct WorkspaceJoinLeaveStoreWorkTests {
    static let sizes = (small: 200, large: 2_000)
    /// The most workspaces one join or leave may read, at any session size: itself and the neighbors up to its
    /// section's nearest member (in ``store(_:grouped:)``'s grouped list, at most the three before it).
    static let bound = 8
    static let groups = (0..<4).map { WorkspaceGroupSnapshot(id: WorkspaceGroupID(rawValue: "g\($0)"), name: "g\($0)", index: $0) }

    static func surface(_ workspace: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(workspace * 100 + 10)) }
    static func pane(_ workspace: Int) -> PaneID { PaneID(rawValue: UInt64(workspace * 100 + 1)) }
    static func screen(_ workspace: Int) -> ScreenID { ScreenID(rawValue: UInt64(workspace * 100 + 2)) }
    static func handle(_ workspace: Int) -> WorkspaceHandle { WorkspaceHandle(rawValue: UInt64(workspace * 100 + 3)) }

    static func workspace(_ index: Int, key: String? = nil, group: WorkspaceGroupID? = nil) -> WorkspaceSnapshot {
        let pane = PaneSnapshot(id: pane(index), tabs: [TabSnapshot(surface: surface(index))])
        let screen = ScreenSnapshot(id: screen(index), active: true, activePane: pane.id, layout: .leaf(pane.id), panes: [pane])
        var snapshot = WorkspaceSnapshot(id: handle(index), key: WorkspaceKey(rawValue: key ?? "ws-\(index)"), name: "w\(index)", screens: [screen])
        snapshot.group = group
        return snapshot
    }

    /// The group of workspace `index` in a grouped list: every fourth is loose, the rest cycle the groups.
    static func group(_ index: Int) -> WorkspaceGroupID? { index % 4 == 0 ? nil : groups[index % groups.count].id }

    /// A loaded store of `count` workspaces (all loose, or `grouped`) at workspace revision 1, with a hook that counts its runs.
    @MainActor final class Rig {
        let store = DaemonStore()
        var hookRuns = 0
        var revision: UInt64 = 1
        var sequence: UInt64 = 0
        var nextWorkspace: Int
        /// Each confirmed workspace as the daemon last sent it, by store id: a move sends it again.
        var entities: [String: WorkspaceSnapshot] = [:]

        init(_ count: Int, grouped: Bool) {
            nextWorkspace = count
            let listed = (0..<count).map {
                WorkspaceJoinLeaveStoreWorkTests.workspace($0, group: grouped ? WorkspaceJoinLeaveStoreWorkTests.group($0) : nil)
            }
            for entity in listed { entities[WorkspaceModel.identity(entity)] = entity }
            store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: listed, groups: grouped ? WorkspaceJoinLeaveStoreWorkTests.groups : []))
            store.onWorkspaceListChanged = { [unowned self] in self.hookRuns += 1 }
        }

        /// Cmd-N at the press: the stand-in joins the list's end. Returns its transaction and key.
        @discardableResult
        func cmdN() -> (ClientTransactionID, WorkspaceKey) {
            let transaction = ClientTransactionID.generate(), key = WorkspaceKey.generate()
            let tab = ProvisionalTab().terminal(TerminalID.generate(), cwd: nil)
            store.intend(.createWorkspace(provisional: ProvisionalWorkspace(key: key, name: "new", tab: tab), index: nil), transaction: transaction)
            return (transaction, key)
        }

        /// A daemon batch about one tab of workspace 2, as status ticks send while a Cmd-N waits.
        func tick() {
            let tab = TabSnapshot(surface: WorkspaceJoinLeaveStoreWorkTests.surface(2), title: "tick \(hookRuns) \(store.sidebarWorkspaceVisits)")
            sequence += 1
            _ = store.apply(batch: [DaemonEventEnvelope(sequence: sequence, event: .tabChanged(TabDelta(
                workspace: WorkspaceJoinLeaveStoreWorkTests.handle(2), screen: WorkspaceJoinLeaveStoreWorkTests.screen(2),
                pane: WorkspaceJoinLeaveStoreWorkTests.pane(2), surface: WorkspaceJoinLeaveStoreWorkTests.surface(2), index: 0, entity: tab)))])
        }

        /// The daemon lists a new workspace at `index` (nil: the end). `key`: a pending Cmd-N's (the daemon's
        /// workspace takes its stand-in over).
        @discardableResult
        func daemonAdds(at index: Int? = nil, key: String? = nil, group: WorkspaceGroupID? = nil) -> DaemonStore.Followup {
            store.apply(added(at: index, key: key, group: group))
        }

        /// The event of a new daemon workspace (see ``daemonAdds(at:key:group:)``), at the next workspace revision.
        func added(at index: Int? = nil, key: String? = nil, group: WorkspaceGroupID? = nil) -> DaemonEvent {
            revision += 1
            nextWorkspace += 1
            var entity = WorkspaceJoinLeaveStoreWorkTests.workspace(nextWorkspace, key: key, group: group)
            // As `create-workspace` answers a Cmd-N: the workspace without a tab (its first tab comes with the intent's transaction).
            if key != nil { entity.screens = [] }
            entities[WorkspaceModel.identity(entity)] = entity
            return .workspaceAdded(WorkspaceDelta(workspace: entity.id, index: index, entity: entity, workspaceRevision: revision))
        }

        /// The event of the daemon moving confirmed workspace `model` to `index`, into `group` when given (`.some(nil)`: out of its group).
        func moved(_ model: WorkspaceModel, to index: Int, group: WorkspaceGroupID?? = nil) -> DaemonEvent? {
            guard var entity = entities[model.id] else { return nil }
            revision += 1
            if let group { entity.group = group }
            entities[model.id] = entity
            return .workspaceMoved(WorkspaceDelta(workspace: model.handle, index: index, entity: entity, workspaceRevision: revision))
        }

        /// One daemon batch of `events`, applied under one lift of the overlay.
        @discardableResult
        func batch(_ events: [DaemonEvent]) -> DaemonStore.Followup {
            store.apply(batch: events.map { event in
                sequence += 1
                return DaemonEventEnvelope(sequence: sequence, event: event)
            })
        }

        /// The daemon closed the confirmed workspace `model`.
        @discardableResult
        func daemonCloses(_ model: WorkspaceModel) -> DaemonStore.Followup {
            revision += 1
            let entity = WorkspaceSnapshot(id: model.handle, key: model.key, name: model.name, screens: [])
            entities[model.id] = nil
            return store.apply(.workspaceClosed(WorkspaceDelta(workspace: model.handle, index: nil, entity: entity, workspaceRevision: revision)))
        }

        /// What `action` cost the store.
        func cost(_ action: (Rig) -> Void) -> Cost {
            let sidebar = store.sidebarWorkspaceVisits, set = store.workspaceSetVisits, hook = hookRuns
            action(self)
            return Cost(sidebar: store.sidebarWorkspaceVisits - sidebar, set: store.workspaceSetVisits - set, hook: hookRuns - hook)
        }

        /// The sections a whole flattening gives for the list as it is, by the store's own rule.
        var wholeSections: [[String]] {
            let known = Set(store.groups.map(\.id))
            var sections = [store.workspaces.filter { $0.group.map { !known.contains($0) } ?? true }.map(\.id)]
            for group in store.groups.sorted(by: { $0.index < $1.index }) {
                sections.append(store.workspaces.filter { $0.group == group.id }.map(\.id))
            }
            return sections
        }

        var sections: [[String]] { store.sidebarSections.map { $0.workspaces.map(\.id) } }
    }

    struct Cost: Equatable, CustomStringConvertible {
        var sidebar: Int
        var set: Int
        var hook: Int
        var description: String { "sidebar visits \(sidebar), set-check visits \(set), membership hook runs \(hook)" }
    }

    /// Runs `action` on a fresh store at both sizes, prints both costs (also when the test passes) and checks them:
    /// equal, under the bound, and `hook` runs of the membership hook.
    static func expectSameCost(_ what: String, grouped: Bool = false, hook: Int, prepare: (Rig) -> Void = { _ in }, _ action: (Rig) -> Void,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        var costs: [Cost] = []
        for count in [sizes.small, sizes.large] {
            let rig = Rig(count, grouped: grouped)
            prepare(rig)
            let cost = rig.cost(action)
            print("join-leave-cost \(what)\(grouped ? " (grouped)" : ""): W=\(count) \(cost)")
            #expect(rig.sections == rig.wholeSections, "\(what) among \(count): the sections are not the whole flattening's", sourceLocation: sourceLocation)
            #expect(rig.store.notifiedWorkspaceList == Set(rig.store.workspaces.map(\.listID)),
                    "\(what) among \(count): the reported workspace set is not the list's", sourceLocation: sourceLocation)
            costs.append(cost)
        }
        #expect(costs[0] == costs[1], "\(what): among \(sizes.small) workspaces \(costs[0]); among \(sizes.large) \(costs[1])", sourceLocation: sourceLocation)
        #expect(costs[1].sidebar <= bound && costs[1].set == 0, "\(what) among \(sizes.large): \(costs[1])", sourceLocation: sourceLocation)
        #expect(costs[1].hook == hook, "\(what) among \(sizes.large): \(costs[1])", sourceLocation: sourceLocation)
    }

    @Test func cmdNsIntentReadsTheNewWorkspaceAndItsNeighbor() {
        Self.expectSameCost("Cmd-N intend", hook: 1) { $0.cmdN() }
        Self.expectSameCost("Cmd-N intend", grouped: true, hook: 1) { $0.cmdN() }
    }

    /// The lift takes the stand-in out and puts it back: the sections and the set are as they were, nothing is
    /// published and the membership pass does not run.
    @Test func aBatchWhileACmdNWaitsReadsOnlyTheStandIn() {
        for grouped in [false, true] {
            var revisions: [Bool] = []
            Self.expectSameCost("a batch during a pending Cmd-N", grouped: grouped, hook: 0, prepare: { $0.cmdN() }) { rig in
                let generation = rig.store.workspaceSetRevision
                rig.tick()
                revisions.append(rig.store.workspaceSetRevision == generation)
            }
            #expect(revisions == [true, true], "a batch that changed no workspace moved the workspace set's revision")
        }
    }

    @Test func aRefusedCmdNReadsOnlyTheStandIn() {
        var pending: ClientTransactionID?
        Self.expectSameCost("a refused Cmd-N", hook: 1, prepare: { pending = $0.cmdN().0 }) { rig in
            if let pending { rig.store.rejectIntent(pending) }
        }
    }

    @Test func theDaemonsNewWorkspaceReadsItAndItsNeighbors() {
        Self.expectSameCost("workspace-added at the end", hook: 1) { #expect($0.daemonAdds() == .none) }
        Self.expectSameCost("workspace-added at the top", hook: 1) { #expect($0.daemonAdds(at: 0) == .none) }
        Self.expectSameCost("workspace-added in the middle", grouped: true, hook: 1) { #expect($0.daemonAdds(at: 101, group: Self.groups[2].id) == .none) }
    }

    /// The daemon's workspace takes the stand-in over (same model, the daemon's handle): a change of the set, as before.
    @Test func theDaemonsTakeoverOfTheStandInReadsOnlyIt() {
        var key: WorkspaceKey?
        Self.expectSameCost("the daemon's workspace for a pending Cmd-N", hook: 1, prepare: { key = $0.cmdN().1 }) { rig in
            #expect(rig.daemonAdds(key: key?.rawValue) == .none)
        }
    }

    @Test func aCloseReadsOnlyTheClosedWorkspace() {
        Self.expectSameCost("workspace-closed", hook: 1) { rig in #expect(rig.daemonCloses(rig.store.workspaces[5]) == .none) }
        Self.expectSameCost("workspace-closed", grouped: true, hook: 1) { rig in #expect(rig.daemonCloses(rig.store.workspaces[150]) == .none) }
    }

    /// A deterministic generator (SplitMix64), so a failure names a step that fails again.
    struct Random {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(bound))
        }
    }

    /// 1,500 random changes in a grouped list: joins and leaves of every kind, and the changes that flatten whole (a
    /// move, a move into or out of a group), alone and in one batch with a join in either order, with Cmd-Ns
    /// waiting meanwhile. After each, the sections are those of a whole flattening, the reported set is the list's,
    /// and the membership hook ran exactly when the set changed. Not covered here: a snapshot between them (it always
    /// flattens whole; `WorkspaceListHookTests` has its set).
    @Test func splicedSectionsAndSetEqualAWholeFlatteningAfterEveryChange() {
        let rig = Rig(40, grouped: true)
        var random = Random(state: 20_261_207)
        var pending: [(ClientTransactionID, WorkspaceKey)] = []
        func confirmed() -> [WorkspaceModel] { rig.store.workspaces.filter { !$0.isProvisional && rig.entities[$0.id] != nil } }
        func someGroup() -> WorkspaceGroupID? { random.next(3) == 0 ? nil : Self.groups[random.next(Self.groups.count)].id }
        for step in 0..<1_500 {
            let before = Set(rig.store.workspaces.map(\.listID)), runs = rig.hookRuns
            let kind = random.next(10)
            switch kind {
            case 7:
                let listed = confirmed()
                if let event = rig.moved(listed[random.next(listed.count)], to: random.next(listed.count), group: random.next(2) == 0 ? nil : .some(someGroup())) {
                    #expect(rig.store.apply(event) == .none)
                }
            case 8:
                // One lift: a join (a splice) and a move (a whole flattening), in either order.
                let listed = confirmed(), moves = random.next(2) == 0
                var events: [DaemonEvent] = []
                if moves, let event = rig.moved(listed[random.next(listed.count)], to: random.next(listed.count)) { events.append(event) }
                events.append(rig.added(at: random.next(rig.store.workspaces.count + 1), group: someGroup()))
                if !moves, let event = rig.moved(listed[random.next(listed.count)], to: random.next(listed.count)) { events.append(event) }
                #expect(rig.batch(events) == .none)
            case 9:
                // One lift, two joins: the second is placed against a list that holds the first.
                #expect(rig.batch([rig.added(at: random.next(rig.store.workspaces.count + 1), group: someGroup()), rig.added(at: 0, group: someGroup())]) == .none)
            case 0: pending.append(rig.cmdN())
            case 1 where !pending.isEmpty: rig.store.rejectIntent(pending.remove(at: random.next(pending.count)).0)
            case 2: rig.tick()
            case 3: #expect(rig.daemonAdds(at: random.next(rig.store.workspaces.count + 1), group: someGroup()) == .none)
            case 4 where !pending.isEmpty: #expect(rig.daemonAdds(key: pending.remove(at: random.next(pending.count)).1.rawValue) == .none)
            case 5:
                let closable = confirmed().filter { $0.id != "ws-2" } // the ticks' workspace stays
                if closable.count > 8 { #expect(rig.daemonCloses(closable[random.next(closable.count)]) == .none) }
            default: #expect(rig.daemonAdds() == .none)
            }
            let after = Set(rig.store.workspaces.map(\.listID))
            #expect(rig.sections == rig.wholeSections, "step \(step) (kind \(kind)): spliced \(rig.sections), whole \(rig.wholeSections)")
            #expect(rig.store.notifiedWorkspaceList == after, "step \(step) (kind \(kind)): the reported set is not the list's")
            #expect((rig.hookRuns != runs) == (after != before), "step \(step) (kind \(kind)): hook runs \(rig.hookRuns - runs), set changed \(after != before)")
            if rig.sections != rig.wholeSections { break }
        }
        #expect(rig.store.mirrorViolations.isEmpty, "\(rig.store.mirrorViolations)")
    }
}
