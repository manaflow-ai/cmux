import AppKit
@testable import CmuxNextAgentLanes
@testable import CmuxNextDesign
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Leo 2026-10-21 (ask-18a79e54a3): "A LOT OF THESE SESSIONS ID IMAGINE DIDNT NECESSSARILY NEED TO SHOW UP ON THE SIDE
/// BY DEFAULT"; 2026-11-25, about the nested helper sessions: "idk who asked for those in teh sidebar. it's weird".
/// Agent-started sessions hide by default, with selected and needs-you exceptions, while lineage nesting stays
/// controlled by the session-tree setting. A parent below the top level starts folded behind a count.
@MainActor @Suite(.serialized) struct SidebarLineageNestingTests {
    private static let coordinator = WorkspaceID("coordinator"), lane = WorkspaceID("lane"), sub = WorkspaceID("sub")
    private static let reviewer = WorkspaceID("reviewer"), mine = WorkspaceID("mine")
    /// coordinator → lane → sub → reviewer, and `mine`, which a person started.
    private static let parents = [lane: coordinator, sub: lane, reviewer: sub]

    private static func sections(_ order: [WorkspaceID], done: Set<WorkspaceID> = []) -> [SidebarSection] {
        [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: order.map { id in
            var ws = SidebarWorkspace(id: id, title: id.rawValue)
            if done.contains(id) { ws.taskStatus = .done }
            return .workspace(ws)
        })]
    }

    private static func rows(_ sections: [SidebarSection], tree: SidebarSessionTreeState?,
                             configure: (inout SidebarLayoutOptions) -> Void = { _ in }) -> [(id: WorkspaceID, content: WorkspaceRowContent)] {
        var o = SidebarLayoutOptions()
        o.sessionTree = tree
        configure(&o)
        return SidebarLayout.make(sections: sections, metrics: .standard, options: o).rows.compactMap { row in
            if case let .workspace(id) = row.key, let content = row.content { (id, content) } else { nil }
        }
    }

    /// The default: the coordinator and the person's own workspace are top level, the lane draws under the
    /// coordinator, and the lane's own sessions (depth 2 and 3) fold into its count.
    @Test func agentStartedSessionsNestAndFoldBelowDepthOne() {
        let tree = SidebarSessionTreeState(parents: Self.parents, foldsDeep: true)
        let drawn = Self.rows(Self.sections([Self.reviewer, Self.mine, Self.sub, Self.coordinator, Self.lane]), tree: tree)
        #expect(drawn.map(\.id) == [Self.mine, Self.coordinator, Self.lane])
        #expect(drawn.map(\.content.treeDepth) == [0, 0, 1])
        let byID = Dictionary(uniqueKeysWithValues: drawn.map { ($0.id, $0.content) })
        #expect(byID[Self.coordinator]?.treeFold == .expanded)
        #expect(byID[Self.lane]?.treeFold == .collapsed)
        // Two idle sessions under the lane: the count says 2 though neither has a state to show.
        #expect(byID[Self.lane]?.rollUp == SidebarTreeRollUp(total: 2))
        #expect(byID[Self.mine]?.treeFold == nil)
    }

    /// Opening the lane shows its sub-session at depth 2, itself folded over the reviewer at depth 3.
    @Test func openingADeepParentShowsOneMoreLevel() {
        var tree = SidebarSessionTreeState(parents: Self.parents, foldsDeep: true)
        tree.opened = [Self.lane]
        let drawn = Self.rows(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer]), tree: tree)
        #expect(drawn.map(\.id) == [Self.coordinator, Self.lane, Self.sub])
        #expect(drawn.map(\.content.treeDepth) == [0, 1, 2])
        #expect(drawn.last?.content.treeFold == .collapsed)
        #expect(drawn.last?.content.rollUp?.total == 1)
        tree.opened = [Self.lane, Self.sub]
        let open = Self.rows(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer]), tree: tree)
        #expect(open.map(\.content.treeDepth) == [0, 1, 2, 3])
        // The user folds the coordinator: everything under it rolls up.
        tree.collapsed = [Self.coordinator]
        let folded = Self.rows(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer]), tree: tree)
        #expect(folded.map(\.id) == [Self.coordinator])
        #expect(folded.first?.content.rollUp?.total == 3)
    }

    /// A fold's state counts too: a waiting session two levels down shows on the lane's roll-up.
    @Test func aDeepFoldRollsUpItsStates() {
        let tree = SidebarSessionTreeState(parents: Self.parents, states: [Self.sub: .running, Self.reviewer: .blocked], foldsDeep: true)
        let lane = Self.rows(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer]), tree: tree).first { $0.id == Self.lane }
        #expect(lane?.content.rollUp == SidebarTreeRollUp(blocked: 1, running: 1, total: 2))
    }

    /// Group members nest and fold the same way as a section's loose rows.
    @Test func groupMembersNestAtDepth() {
        let members = [Self.reviewer, Self.lane, Self.sub, Self.coordinator].map { SidebarWorkspace(id: $0, title: $0.rawValue) }
        let group = SidebarGroup(id: GroupID("g"), name: "GUI push", workspaces: members)
        let sections = [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [.group(group)])]
        let drawn = Self.rows(sections, tree: SidebarSessionTreeState(parents: Self.parents, foldsDeep: true))
        #expect(drawn.map(\.id) == [Self.coordinator, Self.lane])
        #expect(drawn.map(\.content.treeDepth) == [0, 1])
        #expect(drawn.last?.content.treeFold == .collapsed)
    }

    /// A filter opens every fold, deep ones included.
    @Test func aFilterOpensDeepFolds() {
        let tree = SidebarSessionTreeState(parents: Self.parents, foldsDeep: true)
        let all = [Self.coordinator, Self.lane, Self.sub, Self.reviewer]
        let drawn = Self.rows(Self.sections(all), tree: tree) { $0.filterMatches = Set(all) }
        #expect(drawn.map(\.id) == all)
    }

    /// The Done fold with nesting: a Done top-level row takes its subtree into "Done (N)"; a Done lane stays under
    /// its parent, which is not Done.
    @Test func doneFoldMovesWholeRuns() {
        let tree = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator], foldsDeep: true)
        let order = [Self.coordinator, Self.lane, Self.mine]
        let rootDone = Self.rows(Self.sections(order, done: [Self.coordinator]), tree: tree) { $0.foldsDone = true }
        #expect(rootDone.map(\.id) == [Self.mine])
        let laneDone = Self.rows(Self.sections(order, done: [Self.lane]), tree: tree) { $0.foldsDone = true }
        #expect(laneDone.map(\.id) == [Self.coordinator, Self.lane, Self.mine])
    }

    /// A drop gap (a tab dropped from a pane) opens where the new row will draw (#28103 review BLOCK at 9f6d9cda): the
    /// model `[coordinator, mine, lane]` draws `[coordinator, lane, mine]`, and a new row inserted at lane's index is
    /// a root, so it draws after `mine`, not between the coordinator and the lane. Loose rows and a group's members.
    @Test func aDropGapOpensWhereTheDroppedRowWillDraw() throws {
        let tree = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator])
        let order = [Self.coordinator, Self.mine, Self.lane]
        let new = SidebarWorkspace(id: WorkspaceID("new"), title: "new")
        func loose(_ ids: [WorkspaceID], extra: (Int, SidebarWorkspace)? = nil) -> [SidebarSection] {
            var sections = Self.sections(ids)
            if let extra { sections[0].nodes.insert(.workspace(extra.1), at: extra.0) }
            return sections
        }
        func grouped(_ ids: [WorkspaceID], extra: (Int, SidebarWorkspace)? = nil) -> [SidebarSection] {
            var members = ids.map { SidebarWorkspace(id: $0, title: $0.rawValue) }
            if let extra { members.insert(extra.1, at: extra.0) }
            var sections = Self.sections([])
            sections[0].nodes = [.group(SidebarGroup(id: GroupID("g"), name: "G", color: .green, workspaces: members))]
            return sections
        }
        let shapes: [(([WorkspaceID], (Int, SidebarWorkspace)?) -> [SidebarSection], GroupID?)] = [(loose, nil), (grouped, GroupID("g"))]
        for (shape, group) in shapes {
            for index in 0...order.count {
                var o = SidebarLayoutOptions()
                o.sessionTree = tree
                let sections = shape(order, nil)
                o.gap = DropPosition(section: sections[0].id, group: group, index: index)
                o.gapHeight = 30
                let gapped = SidebarLayout.make(sections: sections, metrics: .standard, options: o)
                let gapY = try #require(gapped.gapY, "no gap at \(index) (group \(String(describing: group)))")
                var after = SidebarLayoutOptions()
                after.sessionTree = tree
                let dropped = SidebarLayout.make(sections: shape(order, (index, new)), metrics: .standard, options: after)
                let row = try #require(dropped.row(for: .workspace(new.id)))
                #expect(abs(row.y - gapY) < 0.5, "a drop at \(index) (group \(String(describing: group))) drew at \(row.y), its gap at \(gapY)")
            }
        }
    }

    /// A drag keeps the "Done (N)" folds only when it moves no row the fold would move (`dragUnfolds`). With nesting
    /// the fold still runs, so a drag of a Done row must unfold as it does without the tree: kept folded, the
    /// dragged row would leave its slot and the drop gap would open where the row will not show (Astra on #28103).
    @Test func aDragOfADoneRowUnfoldsWithTheTree() {
        var o = SidebarLayoutOptions()
        (o.foldsDone, o.activeWorkspaceID) = (true, Self.mine)
        o.sessionTree = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator, Self.sub: Self.lane], foldsDeep: true)
        var root = SidebarWorkspace(id: Self.coordinator, title: "coordinator")
        root.taskStatus = .done
        var nested = SidebarWorkspace(id: Self.lane, title: "lane")
        nested.taskStatus = .done
        #expect(SidebarLayout.dragUnfolds([root], options: o), "a Done root")
        #expect(SidebarLayout.dragUnfolds([nested], options: o), "a Done nested row")
        #expect(!SidebarLayout.dragUnfolds([SidebarWorkspace(id: Self.mine, title: "mine")], options: o), "a row outside any Done run")

        // The tree's runs: a live row under a Done root folds with it, and a Done row under a dragged parent draws as
        // a Done top-level row in the drag's base rows, which lack the parent.
        func list(done: Set<WorkspaceID>) -> (WorkspaceID) -> SidebarWorkspace? {
            { id in
                var ws = SidebarWorkspace(id: id, title: id.rawValue)
                if done.contains(id) { ws.taskStatus = .done }
                return ws
            }
        }
        let live = { (id: WorkspaceID) in SidebarWorkspace(id: id, title: id.rawValue) }
        let doneRoot = list(done: [Self.coordinator])
        #expect(SidebarLayout.dragUnfolds([live(Self.lane)], workspace: doneRoot, options: o), "a lane in a Done root's run")
        #expect(SidebarLayout.dragUnfolds([live(Self.sub)], workspace: doneRoot, options: o), "two levels under a Done root")
        #expect(!SidebarLayout.dragUnfolds([live(Self.mine)], workspace: doneRoot, options: o), "a row outside the Done run")
        let doneLane = list(done: [Self.lane])
        #expect(SidebarLayout.dragUnfolds([live(Self.coordinator)], workspace: doneLane, options: o), "the parent of a Done lane")
        #expect(!SidebarLayout.dragUnfolds([live(Self.mine)], workspace: doneLane, options: o), "no Done row above or below")
        // The active row keeps its run in place: dragging the run's other rows moves no fold.
        o.activeWorkspaceID = Self.coordinator
        #expect(!SidebarLayout.dragUnfolds([live(Self.lane)], workspace: doneRoot, options: o), "under the active Done root")
        o.foldsDone = false
        #expect(!SidebarLayout.dragUnfolds([root], workspace: doneRoot, options: o), "no fold")
    }

    /// An idle-only subtree is not empty: its count chip draws.
    @Test func anIdleOnlyRollUpIsNotEmpty() {
        #expect(!SidebarTreeRollUp(total: 2).isEmpty)
        #expect(SidebarTreeRollUp().isEmpty)
        #expect(SidebarTreeRollUp([.idle, .idle]) == SidebarTreeRollUp(total: 2))
    }

    /// Lineage nesting alone (the tree state set, `sidebar.sessionTree` off) draws no keycaps.
    @Test func nestingAloneDrawsNoKeycaps() {
        SidebarSessionTree.shared.state = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator])
        SidebarSessionTree.shared.showsStartedOverride = true
        defer { SidebarSessionTree.shared.showsStartedOverride = nil }
        let savedTree = DesignSettings.shared.sidebarSections.sessionTree
        DesignSettings.shared.sidebarSections.sessionTree = false
        defer {
            SidebarSessionTree.shared.state = nil
            DesignSettings.shared.sidebarSections.sessionTree = savedTree
        }
        let sidebar = SidebarView(model: SidebarModel(sections: Self.sections([Self.coordinator, Self.lane])), design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.renderNow()
        let o = sidebar.list.options(includeGap: false)
        #expect(o.sessionTree != nil)
        #expect(o.keycaps.isEmpty)
        #expect(o.chatHistory == nil)
    }

    /// One workspace listed twice (lane, loose and in a group) nests by each list on its own: in the group, where
    /// its parent is absent, it is a root, so its child there is not hidden and the loose list's folds stay shut.
    @Test func aWorkspaceListedTwiceNestsPerList() {
        let group = SidebarGroup(id: GroupID("g"), name: "g", workspaces: [SidebarWorkspace(id: Self.lane, title: "lane"),
                                                                        SidebarWorkspace(id: Self.sub, title: "sub")])
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .workspace(SidebarWorkspace(id: Self.coordinator, title: "c")), .workspace(SidebarWorkspace(id: Self.lane, title: "l")), .group(group),
        ])])
        #expect(model.listsHolding(Self.lane).count == 2)
        #expect(model.listsHolding(Self.sub).count == 1)
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: true)
        tree.state = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator, Self.sub: Self.lane])
        // In the group, sub draws under lane at depth 1, and lane is a root there (open): sub is visible.
        #expect(tree.drawn?.hidesInFold(Self.sub, lists: model.listsHolding(Self.sub)) == false)
        tree.reveal(Self.sub, lists: model.listsHolding(Self.sub))
        #expect(tree.opened.isEmpty && tree.collapsed.isEmpty)
    }

    /// The lineage arriving after the selection (the feed starts after restored windows) reveals the selection; a
    /// fold the person makes later (same parents) does not undo itself.
    @Test func lateLineageRevealsTheSelectionButAFoldStays() {
        let lineage = SidebarSessionTreeState(parents: Self.parents)
        #expect(SidebarView.revealsSelection(selectionChanged: false, from: nil, to: lineage))
        var folded = lineage
        folded.collapsed = [Self.coordinator]
        #expect(!SidebarView.revealsSelection(selectionChanged: false, from: lineage, to: folded))
        #expect(SidebarView.revealsSelection(selectionChanged: true, from: lineage, to: lineage))
        // Before the feed's first pass reveal does nothing; once the lineage is in, the same reveal opens the folds.
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: true)
        tree.reveal(Self.reviewer, lists: [{ _ in true }])
        #expect(tree.opened.isEmpty)
        tree.state = lineage
        tree.reveal(Self.reviewer, lists: [{ _ in true }])
        #expect(tree.opened == [Self.lane, Self.sub])
    }

    /// A drag can move the current selection into a new list without changing its identity or lineage.
    @Test func movingTheSelectionIntoADeepListRevealsItButManualFoldsStay() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: true)
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        var separate = Self.sections([Self.coordinator, Self.lane, Self.sub])
        separate[0].nodes.append(.group(SidebarGroup(id: GroupID("reviewers"), name: "Reviewers", workspaces: [
            SidebarWorkspace(id: Self.reviewer, title: "reviewer"),
        ])))
        let model = SidebarModel(sections: separate)
        var reveal = SidebarSelectionTreeReveal()
        reveal.update(selection: [Self.reviewer], model: model, tree: tree, force: true)
        #expect(tree.opened.isEmpty)
        #expect(Self.rows(model.sections, tree: tree.drawn).contains { $0.id == Self.reviewer })

        // Model storage receives the move; neither the selected ID nor the daemon parent map changed.
        model.setSections(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer]))
        #expect(!Self.rows(model.sections, tree: tree.drawn).contains { $0.id == Self.reviewer })
        reveal.update(selection: [Self.reviewer], model: model, tree: tree, force: false)
        #expect(tree.opened == [Self.lane, Self.sub])
        #expect(Self.rows(model.sections, tree: tree.drawn).contains { $0.id == Self.reviewer })

        tree.toggle(Self.lane, folded: false)
        reveal.update(selection: [Self.reviewer], model: model, tree: tree, force: false)
        #expect(tree.collapsed.contains(Self.lane))
        #expect(!Self.rows(model.sections, tree: tree.drawn).contains { $0.id == Self.reviewer })
        // An unrelated structural update also preserves that explicit fold.
        model.setSections(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer, Self.mine]))
        reveal.update(selection: [Self.reviewer], model: model, tree: tree, force: false)
        #expect(tree.collapsed.contains(Self.lane))
    }

    /// One render's reveal, as `SidebarView.render` runs it: the force from the drawn tree before and now, then the
    /// selected rows' ancestry.
    private static func render(_ reveal: inout SidebarSelectionTreeReveal, _ tree: SidebarSessionTree, from old: SidebarSessionTreeState?,
                               selection: Set<WorkspaceID>, model: SidebarModel, selectionChanged: Bool = false) {
        reveal.update(selection: selection, model: model, tree: tree,
                      force: SidebarView.revealsSelection(selectionChanged: selectionChanged, from: old, to: tree.drawn))
    }

    /// An agent started or closed elsewhere changes `parents` but not the selected row's ancestors: a fold the person
    /// made above the selection stays closed (router review on #28103: any spawn reopened it).
    @Test func anUnrelatedSpawnOrCloseKeepsAFoldAboveTheSelection() {
        let other = WorkspaceID("other")
        let tree = SidebarSessionTree(defaults: UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard, showsStarted: true)
        let model = SidebarModel(sections: Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer, Self.mine, other]))
        var reveal = SidebarSelectionTreeReveal()
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        Self.render(&reveal, tree, from: nil, selection: [Self.reviewer], model: model, selectionChanged: true)
        #expect(tree.opened == [Self.lane, Self.sub])
        // The person folds the lane above the selection.
        var old = tree.drawn
        tree.toggle(Self.lane, folded: false)
        Self.render(&reveal, tree, from: old, selection: [Self.reviewer], model: model)
        #expect(tree.collapsed.contains(Self.lane))
        // An agent in `mine` starts a session: the selection's chain is unchanged.
        old = tree.drawn
        tree.state = SidebarSessionTreeState(parents: Self.parents.merging([other: Self.mine]) { $1 })
        Self.render(&reveal, tree, from: old, selection: [Self.reviewer], model: model)
        #expect(tree.collapsed.contains(Self.lane), "a spawn elsewhere")
        // That session closes.
        old = tree.drawn
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        model.setSections(Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer, Self.mine]))
        Self.render(&reveal, tree, from: old, selection: [Self.reviewer], model: model)
        #expect(tree.collapsed.contains(Self.lane), "a close elsewhere")
        #expect(!SidebarView.revealsSelection(selectionChanged: false, from: SidebarSessionTreeState(parents: Self.parents),
                                              to: SidebarSessionTreeState(parents: Self.parents.merging([other: Self.mine]) { $1 })))
    }

    /// The selected row moved under a folded ancestor (its own chain changed): the folds above it open.
    @Test func reparentingTheSelectionUnderAFoldRevealsIt() {
        let tree = SidebarSessionTree(defaults: UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard, showsStarted: true)
        let model = SidebarModel(sections: Self.sections([Self.coordinator, Self.lane, Self.mine]))
        var reveal = SidebarSelectionTreeReveal()
        tree.state = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator])
        Self.render(&reveal, tree, from: nil, selection: [Self.mine], model: model, selectionChanged: true)
        var old = tree.drawn
        tree.toggle(Self.coordinator)
        Self.render(&reveal, tree, from: old, selection: [Self.mine], model: model)
        #expect(tree.collapsed == [Self.coordinator])
        // `mine` now lists under the lane, itself folded (below the top level) under the folded coordinator.
        old = tree.drawn
        tree.state = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator, Self.mine: Self.lane])
        Self.render(&reveal, tree, from: old, selection: [Self.mine], model: model)
        #expect(tree.collapsed.isEmpty)
        #expect(tree.opened == [Self.lane])
        #expect(Self.rows(model.sections, tree: tree.drawn).contains { $0.id == Self.mine })
    }

    /// The lineage's first arrival (the feed starts after restored windows) reveals the selection, past a fold kept
    /// from the last launch.
    @Test func theFirstLineageRevealsTheSelection() {
        let tree = SidebarSessionTree(defaults: UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard, showsStarted: true)
        tree.toggle(Self.coordinator)
        let model = SidebarModel(sections: Self.sections([Self.coordinator, Self.lane, Self.sub]))
        var reveal = SidebarSelectionTreeReveal()
        Self.render(&reveal, tree, from: nil, selection: [Self.sub], model: model, selectionChanged: true)
        #expect(tree.collapsed == [Self.coordinator])
        let old = tree.drawn
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        Self.render(&reveal, tree, from: old, selection: [Self.sub], model: model)
        #expect(tree.collapsed.isEmpty)
        #expect(tree.opened == [Self.lane])
        #expect(SidebarView.revealsSelection(selectionChanged: false, from: SidebarSessionTreeState(), to: SidebarSessionTreeState(parents: Self.parents)))
    }

    /// The row's chevron toggles from what it draws: a deep parent starts folded, so its first press opens it.
    @Test func togglingADeepParentOpensItAndPersists() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: true)
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        #expect(tree.drawn?.foldsDeep == true)
        #expect(tree.drawn?.isFolded(Self.lane, depth: 1) == true)
        tree.toggle(Self.lane, folded: true)
        #expect(tree.drawn?.isFolded(Self.lane, depth: 1) == false)
        #expect(SidebarSessionTree(defaults: defaults, showsStarted: true).opened == [Self.lane]) // the next launch
        tree.toggle(Self.lane, folded: false)
        #expect(tree.drawn?.isFolded(Self.lane, depth: 1) == true)
        #expect(tree.opened.isEmpty)
    }

    /// Selecting a session a deep fold hides opens the folds above it.
    @Test func revealOpensDeepAncestors() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: true)
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        let oneList: [(WorkspaceID) -> Bool] = [{ _ in true }]
        #expect(tree.drawn?.hidesInFold(Self.reviewer, lists: oneList) == true)
        tree.reveal(Self.reviewer, lists: oneList)
        #expect(tree.opened == [Self.lane, Self.sub])
        #expect(tree.drawn?.hidesInFold(Self.reviewer, lists: oneList) == false)
    }

    /// A row whose parent sits in another list draws at the top level of its own list: no fold hides it, and
    /// selecting it opens nothing in the other list. A cycle nests nothing either.
    @Test func aParentInAnotherListOrACycleHidesAndOpensNothing() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: true)
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        // sub is listed apart from lane (another group); lane and coordinator share a list.
        let list1: [(WorkspaceID) -> Bool] = [{ $0 == Self.sub || $0 == Self.reviewer }]
        #expect(tree.drawn?.hidesInFold(Self.sub, lists: list1) == false)
        tree.reveal(Self.sub, lists: list1)
        #expect(tree.opened.isEmpty)
        // The reviewer draws under sub, a root of list 1: sub is open at depth 0, so nothing hides it.
        #expect(tree.drawn?.hidesInFold(Self.reviewer, lists: list1) == false)
        let x = WorkspaceID("x"), y = WorkspaceID("y")
        tree.state = SidebarSessionTreeState(parents: [x: y, y: x])
        #expect(tree.drawn?.hidesInFold(x, lists: [{ _ in true }]) == false)
        tree.reveal(x, lists: [{ _ in true }])
        #expect(tree.opened.isEmpty && tree.collapsed.isEmpty)
    }

    /// The feed's shaping: nesting keeps the parents and asks GitHub nothing; `nests` false (no caller passes it now:
    /// the lineage always runs, to nest or to hide) keeps none. Nesting with no lineage shows no tree.
    @Test func theFeedShapesTheLineage() {
        let pass = SidebarSessionTreeFeed.Pass(state: SidebarSessionTreeState(parents: Self.parents), asks: [])
        let nesting = SidebarSessionTreeFeed.shaped(pass, sessionTree: false, nests: true, reads: false)
        #expect(nesting.showsTree && !nesting.readsPullRequests)
        #expect(nesting.state.parents == Self.parents)
        let off = SidebarSessionTreeFeed.shaped(pass, sessionTree: true, nests: false, reads: true)
        #expect(off.showsTree && off.readsPullRequests)
        #expect(off.state.parents.isEmpty)
        let flat = Self.rows(Self.sections([Self.reviewer, Self.coordinator, Self.lane]), tree: off.state)
        #expect(flat.map(\.id) == [Self.reviewer, Self.coordinator, Self.lane])
        // Nesting with no lineage shows no tree: the list lays out as with nesting off (Recents, Settled, the fast insert).
        let none = SidebarSessionTreeFeed.Pass(state: SidebarSessionTreeState(parents: [:]), asks: [])
        #expect(!SidebarSessionTreeFeed.shaped(none, sessionTree: false, nests: true, reads: false).showsTree)
        #expect(SidebarSessionTreeFeed.shaped(none, sessionTree: true, nests: true, reads: false).showsTree)
    }

    // MARK: Sessions started by agents hide by default (Leo 2026-11-25, about the nested helper sessions: "idk who
    // asked for those in teh sidebar. it's weird")

    /// The default: `sidebar.showAgentSessions` is off, a regular setting (no Debug tunable), and the shared tree
    /// reads it, so every agent-started session draws no row; the person's own rows draw as before.
    @Test func agentStartedSessionsHideByDefault() {
        #expect(SidebarSectionsPreferences().showAgentSessions == false)
        #expect(SidebarSectionsPreferences.defaults.showAgentSessions == false)
        #expect(!SidebarTunables.all.contains { $0.key == "sidebar.lineageNesting" })
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults) // no override: the person's setting
        let saved = DesignSettings.shared.sidebarSections.showAgentSessions
        DesignSettings.shared.sidebarSections.showAgentSessions = false
        defer { DesignSettings.shared.sidebarSections.showAgentSessions = saved }
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        #expect(tree.drawn?.hidesStarted == true)
        let drawn = Self.rows(Self.sections([Self.reviewer, Self.mine, Self.sub, Self.coordinator, Self.lane]), tree: tree.drawn)
        #expect(drawn.map(\.id) == [Self.mine, Self.coordinator])
        #expect(drawn.allSatisfy { $0.content.treeDepth == 0 && $0.content.treeFold == nil && $0.content.rollUp == nil })
        // In a group too: the members an agent started draw no row.
        let group = SidebarGroup(id: GroupID("g"), name: "g", workspaces: [SidebarWorkspace(id: Self.coordinator, title: "c"),
                                                                        SidebarWorkspace(id: Self.lane, title: "l"),
                                                                        SidebarWorkspace(id: Self.mine, title: "m")])
        let grouped = [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [.group(group)])]
        #expect(Self.rows(grouped, tree: tree.drawn).map(\.id) == [Self.coordinator, Self.mine])
        // A filter finds them all.
        let found = Self.rows(Self.sections([Self.coordinator, Self.lane]), tree: tree.drawn) {
            $0.filterMatches = [Self.coordinator, Self.lane]
        }
        #expect(found.map(\.id) == [Self.coordinator, Self.lane])
        #expect(found.allSatisfy { $0.content.treeDepth == 0 }, "a found helper draws flat, not under its parent")
    }

    /// A session that needs the person (a permission or a question: blocked) never hides: it draws as its own top-level
    /// row, and its agent-started ancestors stay hidden (Leo 2026-11-27: no nesting under the parent). A session that
    /// only runs, failed or finished stays hidden. Its row's own hook state counts as well as acpmux's lane state.
    @Test func aSessionThatNeedsYouStaysVisible() {
        var tree = SidebarSessionTreeState(parents: Self.parents, states: [Self.reviewer: .blocked, Self.sub: .running],
                                           foldsDeep: true, hidesStarted: true)
        let order = Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer, Self.mine])
        let drawn = Self.rows(order, tree: tree)
        // The working one draws too (Leo 12-06: "just show these on my sidebar").
        #expect(drawn.map(\.id) == [Self.coordinator, Self.sub, Self.reviewer, Self.mine])
        #expect(drawn.map(\.content.treeDepth) == [0, 0, 0, 0])
        // Open: nothing folds while agent-started rows hide, so no fold can hide the one waiting.
        #expect(drawn.allSatisfy { $0.content.treeFold == nil && $0.content.rollUp == nil })
        tree.states = [Self.reviewer: .failed, Self.sub: .running, Self.lane: .finishedUnread]
        #expect(Self.rows(order, tree: tree).map(\.id) == [Self.coordinator, Self.sub, Self.mine])
        tree.states = [Self.reviewer: .failed, Self.sub: .idle, Self.lane: .finishedUnread]
        #expect(Self.rows(order, tree: tree).map(\.id) == [Self.coordinator, Self.mine])
        // A terminal agent's hook says it waits (no lane): the row stays.
        tree.states = [:]
        var waiting = order
        waiting[0].nodes[1] = .workspace({ var ws = SidebarWorkspace(id: Self.lane, title: "lane"); ws.activity = .waiting; return ws }())
        let waitingRows = Self.rows(waiting, tree: tree)
        #expect(waitingRows.map(\.id) == [Self.coordinator, Self.lane, Self.mine])
        #expect(waitingRows.map(\.content.treeDepth) == [0, 0, 0])
        // A known idle lane wins over a stale hook-level waiting state after the layout shape filters ordinary lane
        // states. The helper stays hidden instead of reappearing because its hook has not cleared yet.
        var staleHook = Self.sections([Self.coordinator, Self.lane])
        staleHook[0].nodes[1] = .workspace({ var ws = SidebarWorkspace(id: Self.lane, title: "lane"); ws.activity = .waiting; return ws }())
        let idleLane = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator],
                                               pullRequests: [Self.lane: SidebarPullRequestBadge(count: 1, status: .attention)],
                                               states: [Self.lane: .idle], hidesStarted: true)
        #expect(idleLane.shape.pullRequests.isEmpty)
        #expect(Self.rows(staleHook, tree: idleLane.shape).map(\.id) == [Self.coordinator])
        // The row index lays the list out again when a hidden row starts or stops waiting, not on its other changes.
        let idle = SidebarWorkspace(id: Self.lane, title: "lane")
        var asks = idle
        asks.activity = .waiting
        var stepped = idle
        stepped.title = "lane, step 2"
        #expect(tree.patchChangesHidden(from: idle, to: asks))
        #expect(tree.patchChangesHidden(from: asks, to: idle))
        #expect(!tree.patchChangesHidden(from: idle, to: stepped))
        var works = idle
        works.activity = .working(progress: nil)
        var worksOn = works
        worksOn.title = "lane, step 3"
        #expect(tree.patchChangesHidden(from: idle, to: works), "a hidden row starting work shows")
        #expect(tree.patchChangesHidden(from: works, to: idle), "and hides once it ends")
        #expect(!tree.patchChangesHidden(from: works, to: worksOn), "a step while it works")
        tree.hidesStarted = false
        #expect(!tree.patchChangesHidden(from: idle, to: asks))
    }

    /// A state-only transition keeps the cheap state path for ordinary work, but a hidden helper becoming blocked
    /// changes the drawn row set and therefore advances the shape revision used by sidebar observation.
    @Test func blockedStateChangesTheHiddenRowsShape() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: false)
        tree.state = SidebarSessionTreeState(parents: [Self.lane: Self.coordinator], states: [Self.lane: .idle])
        let initialShape = tree.shapeRevision
        let initialStates = tree.statesRevision
        tree.state?.states[Self.lane] = .finishedUnread
        #expect(tree.shapeRevision == initialShape)
        #expect(tree.statesRevision > initialStates)
        // Leo 12-06: "just show these on my sidebar": a hidden helper whose turn starts shows, and hides once it ends.
        tree.state?.states[Self.lane] = .running
        #expect(tree.shapeRevision > initialShape)
        #expect(tree.drawn?.needsPerson == [Self.lane])
        let working = tree.shapeRevision
        tree.state?.states[Self.coordinator] = .running
        #expect(tree.shapeRevision == working, "a top-level lane's turn stays on the state path")
        tree.state?.states[Self.lane] = .idle
        #expect(tree.shapeRevision > working)
        #expect(tree.drawn?.needsPerson == [])
        let beforeBlocked = tree.shapeRevision
        tree.state?.states[Self.lane] = .blocked
        #expect(tree.shapeRevision > beforeBlocked)
        #expect(tree.drawn?.needsPerson == [Self.lane])
    }

    /// Selecting a hidden session (Command-K, a notification, the needs-you tray, Go to Chat from its parent chat's
    /// list) shows it as its own top-level row while it stays selected, never under its parent; selecting a person's
    /// row changes nothing drawn.
    @Test func aSelectedHiddenSessionShowsAsItsOwnRow() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults, showsStarted: false)
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        let order = Self.sections([Self.coordinator, Self.lane, Self.sub, Self.reviewer, Self.mine])
        #expect(tree.drawn(keeping: [Self.mine]) == tree.drawn)
        let shown = Self.rows(order, tree: tree.drawn(keeping: [Self.sub]))
        #expect(shown.map(\.id) == [Self.coordinator, Self.sub, Self.mine])
        #expect(shown.map(\.content.treeDepth) == [0, 0, 0])
        #expect(Self.rows(order, tree: tree.drawn).map(\.id) == [Self.coordinator, Self.mine])
    }

    /// The toggle on (`sidebar.showAgentSessions`) brings back the nesting as it was: agent-started sessions under
    /// their parents, a parent below the top level folded behind its count.
    @Test func theToggleBringsBackTheNesting() {
        let defaults = UserDefaults(suiteName: "SidebarLineageNestingTests.\(UUID().uuidString)") ?? .standard
        let tree = SidebarSessionTree(defaults: defaults)
        let saved = DesignSettings.shared.sidebarSections.showAgentSessions
        defer { DesignSettings.shared.sidebarSections.showAgentSessions = saved }
        tree.state = SidebarSessionTreeState(parents: Self.parents)
        DesignSettings.shared.sidebarSections.showAgentSessions = true
        #expect(tree.drawn?.hidesStarted == false)
        let drawn = Self.rows(Self.sections([Self.reviewer, Self.mine, Self.sub, Self.coordinator, Self.lane]), tree: tree.drawn)
        #expect(drawn.map(\.id) == [Self.mine, Self.coordinator, Self.lane])
        #expect(drawn.map(\.content.treeDepth) == [0, 0, 1])
        #expect(drawn.last?.content.treeFold == .collapsed)
        DesignSettings.shared.sidebarSections.showAgentSessions = false
        #expect(Self.rows(Self.sections([Self.reviewer, Self.mine, Self.sub, Self.coordinator, Self.lane]), tree: tree.drawn).map(\.id)
            == [Self.mine, Self.coordinator])
    }

    /// The setting's generated default (schemas/settings/source/sidebar.json) is off: hidden.
    @Test func theSettingDefaultsOff() {
        #expect(SidebarSectionsSetting.showAgentSessionsDefault == false)
    }
}
