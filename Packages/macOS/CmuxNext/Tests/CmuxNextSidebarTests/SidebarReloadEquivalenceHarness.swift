import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import QuartzCore

/// The kinds of operation `SidebarReloadEquivalenceTests` drives, by the name its count report prints.
nonisolated enum ReloadEquivKind: String, CaseIterable {
    case memberCreate = "member_create", memberClose = "member_close", memberMoveWithin = "member_move_within"
    case memberMoveAcross = "member_move_across", memberToTopLevel = "member_to_top_level", topLevelToMember = "top_level_to_member"
    case topCreate = "top_create", topClose = "top_close", topMove = "top_move"
    case groupCreate = "group_create", groupClose = "group_close", groupMove = "group_move", groupRename = "group_rename"
    case groupRecolor = "group_recolor", groupFold = "group_fold", groupUnfold = "group_unfold", groupFoldBySet = "group_fold_by_set"
    case contentTitle = "content_title", contentHeight = "content_height", unreadFlip = "unread_flip", activityFlip = "activity_flip"
    case pinFlip = "pin_flip", archiveFlip = "archive_flip"
    case batchOneSet = "batch_one_set", missedSets = "missed_sets", patchBeforeRender = "patch_before_render"
    case heldRelease = "held_release", scrollHold = "scroll_hold", animatedThenSet = "animated_then_set"
    case filterCycle = "filter_cycle", groupByCycle = "group_by_cycle", select, scroll

    /// The edits of the document one set shows: what a batch, several sets before one render, a held change and a
    /// change under a filter are made of.
    static let edits: [ReloadEquivKind] = [
        .memberCreate, .memberClose, .memberMoveWithin, .memberMoveAcross, .memberToTopLevel, .topLevelToMember, .topCreate,
        .topClose, .topMove, .groupCreate, .groupClose, .groupMove, .groupRename, .groupRecolor, .groupFoldBySet, .pinFlip,
        .archiveFlip,
    ]

    /// The edits that change which rows the list draws or their order: a set of one is a change the list holds while
    /// the pointer is over its rows.
    static let structural: [ReloadEquivKind] = [
        .memberCreate, .memberClose, .memberMoveWithin, .memberMoveAcross, .memberToTopLevel, .topLevelToMember, .topCreate,
        .topClose, .topMove, .groupCreate, .groupMove,
    ]

    /// How often the generator picks the kind, in parts of the sum. The animated operation waits for real motion and
    /// the two cycles lay out every row three times, so they are rare.
    var weight: Int {
        switch self {
        case .memberCreate, .memberClose, .memberMoveWithin, .memberMoveAcross, .memberToTopLevel, .topLevelToMember,
             .topCreate, .topClose, .topMove: 8
        case .contentTitle: 6
        case .contentHeight, .unreadFlip, .activityFlip, .groupFold, .groupUnfold, .patchBeforeRender, .scroll: 5
        case .groupCreate, .groupClose, .groupMove, .batchOneSet, .missedSets, .heldRelease, .select: 4
        case .groupRename, .groupRecolor, .scrollHold: 3
        case .groupFoldBySet, .pinFlip, .archiveFlip, .filterCycle: 2
        case .animatedThenSet, .groupByCycle: 1
        }
    }
}

/// One long-lived sidebar for `SidebarReloadEquivalenceTests`: a model, its `SidebarView` in a borderless window, the
/// document the operations edit, the seeded generator, and the counts per kind of operation. The operations are in
/// `SidebarReloadEquivalenceOperations.swift` and `SidebarReloadEquivalenceScenarios.swift`, the checks in
/// `SidebarReloadEquivalenceChecks.swift`.
@MainActor final class ReloadEquivHarness {
    /// The sidebar's counters over the operations of one kind (`SidebarPerfCounters`), the checks' own work left out.
    struct Tally {
        var ops = 0, full = 0, layoutRows = 0, reloads = 0, sets = 0, cacheRows = 0, patches = 0, folds = 0
        /// Operations that found nothing to change (no group to open, no member to move): counted in `ops`, no work.
        var idle = 0
        /// Why each full reload laid out every row (`reload_full@<reason>`), where the list counts it.
        var reasons: [String: Int] = [:]

        /// Adds one counter report. `nodes`: the model's top-level nodes when it was read.
        mutating func add(_ report: [String: Int], nodes: Int) {
            layoutRows += report["layout_rows"] ?? 0
            reloads += report["list_reloads"] ?? 0
            sets += report["section_sets"] ?? 0
            patches += report["row_patches"] ?? 0
            folds += report["group_folds"] ?? 0
            let cached = report["row_cache_rows"] ?? 0
            cacheRows += cached
            // The list's own count of reloads that laid out every row, where it has one. Without it: a full reload
            // takes every top-level node into the row caches once (`rebuildRowCaches`), and a splice takes none.
            full += report["list_reloads_full"] ?? (nodes > 0 ? Int((Double(cached) / Double(nodes)).rounded()) : 0)
            for (key, count) in report where key.hasPrefix("reload_full@") && count > 0 {
                reasons[String(key.dropFirst("reload_full@".count)), default: 0] += count
            }
        }

        mutating func add(_ other: Tally) {
            ops += other.ops
            idle += other.idle
            full += other.full
            layoutRows += other.layoutRows
            reloads += other.reloads
            sets += other.sets
            cacheRows += other.cacheRows
            patches += other.patches
            folds += other.folds
            for (reason, count) in other.reasons { reasons[reason, default: 0] += count }
        }

        /// The report's line for one kind: the asked fields first, then what explains them.
        func line(rows: Int, kind: String) -> String {
            var line = "EQUIV rows=\(rows) kind=\(kind) ops=\(ops) full=\(full) layout_rows=\(layoutRows) reloads=\(reloads) "
                + "sets=\(sets) row_cache_rows=\(cacheRows) row_patches=\(patches) group_folds=\(folds) idle=\(idle)"
            if !reasons.isEmpty {
                line += " reasons=" + reasons.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
            }
            return line
        }
    }

    let rows: Int
    let seed: UInt64
    var random: ReloadEquivRandom
    var doc: ReloadEquivDoc
    let model: SidebarModel
    let sidebar: SidebarView
    let window: NSWindow
    var list: SidebarListView { sidebar.list }

    /// What `SidebarModel.noteUserIntent` and `followsUserIntent` read. The test moves it, never the wall clock: only
    /// the animated operation's changes are the user's, however long a check before or after them takes.
    var now = ContinuousClock.now
    /// What the list's pointer test answers (`SidebarListView.pointerIsOverList`): true makes a change nobody asked
    /// for wait (`holdsModelChangeNow`). The build Mac's real pointer is never read.
    var pointerOverRows = false
    /// What the operation in progress did, for a failure's message.
    var note = ""
    /// The note of an operation that found nothing to change.
    static let noCandidate = "no candidate"
    /// The row the last edit added or moved, if it did.
    var lastRow: WorkspaceID?
    /// Kinds left out of this run (`CMUX_EQUIV_SKIP`).
    var skipped: Set<ReloadEquivKind> = []

    var tallies: [ReloadEquivKind: Tally] = [:]
    private var pending = Tally()
    private var counting = false
    /// Changes that waited under the pointer, and ones that waited when no operation held the pointer over the rows.
    var holds = 0, unexpectedHolds = 0
    /// Layout checks that found only y or height differences under `layoutEpsilon` (float rounding).
    var roundingOnly = 0
    var checks = 0, heavyChecks = 0
    /// Each kind once, in a seeded order: the first operations of a run.
    private var coverage: [ReloadEquivKind] = []

    /// The check's own layout caches at a size where making every row's content again per check costs too much: the
    /// model's caches are never handed to the check's layout, so a check sweeps nothing out of them.
    let checkContents = RowContentCache()
    let checkRules = RustReplyCache<ListRule, ListReply>()

    init(rows: Int, seed: UInt64) {
        _ = NSApplication.shared
        self.rows = rows
        self.seed = seed
        var random = ReloadEquivRandom(seed: seed)
        let doc = ReloadEquivDoc(rows: rows, random: &random)
        self.random = random
        self.doc = doc
        let active = doc.looseRows().first.flatMap { doc.workspace(at: $0)?.id }
        let model = SidebarModel(sections: doc.sections, activeWorkspaceID: active)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        self.model = model
        self.sidebar = sidebar
        window = Self.show(sidebar, x: 40)
        model.userIntentClock = { [weak self] in self?.now ?? .now }
        sidebar.list.pointerIsOverList = { [weak self] _ in self?.pointerOverRows ?? false }
        // The build Mac's pointer may rest over the window: no row lights and no hover card opens under it (a shown
        // card holds a model change as the pointer over the rows does).
        sidebar.list.hoverOccluded = { _ in true }
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
    }

    /// `sidebar` in a borderless window of the sidebar's size, ordered in without taking focus.
    static func show(_ sidebar: SidebarView, x: CGFloat) -> NSWindow {
        let frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        let window = NSWindow(contentRect: frame.offsetBy(dx: x, dy: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = frame
        window.orderFrontRegardless()
        return window
    }

    /// The first turns of the window, a first structural set and a full reload: the operations start from a list at
    /// rest that shows a full layout of the model (a splice base).
    func warmUp() async {
        await Self.turn(window)
        set()
        render()
        list.reload(animated: false, fromModel: true)
        await Self.turn(window)
    }

    /// One main-thread turn, no clock: main-actor tasks and main-queue blocks queued before it run, the run loop's due
    /// sources and timers fire, then `window` lays out, draws and commits.
    static func turn(_ window: NSWindow?) async {
        await Task.yield()
        runLoopPassAndCommit(window)
    }

    /// The synchronous half of `turn`.
    static func runLoopPassAndCommit(_ window: NSWindow?) {
        RunLoop.main.run(mode: .default, before: Date())
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.displayIfNeeded()
        CATransaction.flush()
    }

    // MARK: The model's entry points

    /// Hands the document to the model, as the App's row feed does after any change of it.
    func set() { model.setSections(doc.sections) }

    /// Shows the model as the App's render does (`SidebarView.renderNow`). A change nobody asked for waits while the
    /// pointer is over the rows; outside the hold operations nothing should wait, so a change that does is let go as
    /// the window's first rows are (`showRowsOfTheMaking`) and counted.
    func render() {
        sidebar.renderNow()
        if list.holdsModelChange, !pointerOverRows {
            unexpectedHolds += 1
            list.releaseHeldModelChange()
        }
    }

    func setAndRender() {
        set()
        render()
    }

    // MARK: The generator

    /// The kind of operation `index`: each kind once first, in a seeded order (the few operations of the largest size
    /// still drive every kind), then by weight.
    func nextKind(_ index: Int) -> ReloadEquivKind {
        let kinds = ReloadEquivKind.allCases.filter { !skipped.contains($0) }
        guard !kinds.isEmpty else { return .scroll }
        if index == 0 {
            coverage = kinds
            for at in coverage.indices.reversed() where at > 0 { coverage.swapAt(at, random.below(at + 1)) }
        }
        if index < coverage.count { return coverage[index] }
        var roll = random.below(kinds.reduce(0) { $0 + $1.weight })
        for kind in kinds {
            roll -= kind.weight
            if roll < 0 { return kind }
        }
        return kinds[0]
    }

    // MARK: Counts

    /// Starts an operation: its counts begin at zero. Reduce Motion is pinned again for it (another suite's test may
    /// have changed the process-wide override while this one waited).
    func begin(_ kind: ReloadEquivKind) {
        if kind != .animatedThenSet, Motion.reduceMotionOverride != true { Motion.reduceMotionOverride = true }
        note = ""
        pending = Tally()
        resumeCounting()
    }

    /// Ends an operation: what the sidebar counted for it goes to its kind.
    func end(_ kind: ReloadEquivKind) {
        pauseCounting()
        pending.ops = 1
        pending.idle = note == Self.noCandidate ? 1 : 0
        tallies[kind, default: Tally()].add(pending)
    }

    /// The counters are process-wide and a check's own layout adds to them: a check pauses the count and starts it
    /// again from zero, so an operation's counts are the model's and the list's work, never a check's.
    func resumeCounting() {
        _ = SidebarPerfCounters.report(reset: true)
        counting = true
    }

    func pauseCounting() {
        guard counting else { return }
        counting = false
        pending.add(SidebarPerfCounters.report(reset: true), nodes: model.sections.reduce(0) { $0 + $1.nodes.count })
    }

    /// The report: one line per kind of operation that ran, in the kinds' order.
    static func reportLines(_ tallies: [ReloadEquivKind: Tally], rows: Int) -> [String] {
        ReloadEquivKind.allCases.compactMap { kind in tallies[kind].map { $0.line(rows: rows, kind: kind.rawValue) } }
    }
}
