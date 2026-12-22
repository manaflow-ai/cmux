import AppKit
import CmuxMetalList
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import QuartzCore

/// The sidebar list drawn by one Metal view (`CMUX_METAL_LIST=1` or `sidebar.metalList`, `SidebarMetalSwitch`).
///
/// The list stays what it is: its layout (`SidebarListView.displayed`, from `SidebarModel` through `SidebarLayout`), its
/// clicks, hover, menus, keys, rename, hover cards and its whole drag (planning, autoscroll, the document drop, the
/// card) run as today on the list's own view, which keeps the top of the scroll view. What changes is who draws the
/// rows and the group lines: a `MetalListView` under the clip, scrolled with it, one Metal row per layout row at the
/// layout's own y, each drawn from its row view's own code (`SidebarMetalList+Draw`). The list realizes row views only
/// for what a person touches (the hovered row's buttons, the selected row, a rename, the group editor, the stuck
/// header; every row once an accessibility client reads the list), and those views draw nothing (`hideRowViews`): the
/// lifted card, the rename field, the chat history, the drag gap and the reveal flash still draw on the list as today.
@MainActor
final class SidebarMetalList {
    weak var list: SidebarListView?
    let view: MetalListView
    let canvas = SidebarMetalCanvas()
    let shelf = SidebarMetalShelf()
    let presenter: SidebarMetalPresenter
    let images = SidebarMetalImages()
    /// One configured row view per row class, the row the Metal list lays out now (`template(for:)`).
    let templates = SidebarMetalTemplates()
    /// The rows' drawings by what they show (`SidebarMetalLooks`).
    let looks = SidebarMetalLooks()
    /// The group line slices' drawings by what they show (`drawLine`).
    let lineLooks = SidebarMetalLooks()
    /// The group line view each line slice is drawn from.
    let lineTemplate = GroupLineView()
    /// Debug counters (the bench's counters).
    var counters = Counters()
    /// Rows their own views draw while they move or their controls are lit, the end of their animations, and the timer
    /// for the first end (`SidebarMetalList+LiveRows`).
    var liveRows: Set<SidebarRowKey> = [], liveEnds: [SidebarRowKey: CFTimeInterval] = [:]
    var liveChanged = false
    /// Kept rows whose own view moved (`recheckKeptViews`): their next draw is from the template, so it says whether
    /// they are live, and not from their kept look.
    var redrawsFresh: Set<SidebarRowKey> = []
    /// Live rows live only because their own view draws them (`isLit`: the hover, a lit control), with no template laid
    /// out: once that ends and their view is still, they replay their kept look (`drawSlot`).
    var litRows: Set<SidebarRowKey> = []
    let liveTimer = DemandTimer(owner: "SidebarMetalList.liveEnds")
    /// The row being drawn's configure, settle and compile, milliseconds (`Counters.drawMaxConfigureMs`).
    var rowStages: (configure: Double, settle: Double, compile: Double) = (0, 0, 0)

    /// A new `displayed` (an apply, a drag's look, a fold, a patch) waits for the end of this run loop turn: the code
    /// that set it goes on to set what goes with it (the suppressed rows, the selection), and the Metal list takes it
    /// all at once before Core Animation commits the turn (`flushObserver`).
    private var layoutDirty = false
    /// The apply's own animation flag (`applied`); nil: a drag look, a fold or a patch, which animate.
    private var pendingAnimated: Bool?
    /// The motion of the change the next snapshot shows: a fold, an insert's motion, its begin (`SidebarMetalList+Fold`).
    var change = SidebarMetalChange()
    /// The rows' content may have changed with no change to their layout rows (a reload reads the model again).
    private var contentDirty = false
    private var statesDirty = false
    private var changedRows: Set<SidebarRowKey> = []
    /// The rows the drag hid at the last flush (`suppressed`, the card's riders): a row whose state changes off screen
    /// is laid out again too, or its cached drawing would show beside the card when autoscroll brings it in.
    private var lastHidden: Set<SidebarRowKey> = []
    /// The held rows' hover and drop marks at the last flush (`rowMarks`).
    private(set) var lastMarks: [SidebarRowKey: UInt8] = [:]
    /// An accessibility client read the list (`accessibilityRead`): it realizes its row views as today (drawing nothing).
    private(set) var realizesRows = false
    /// When an accessibility client last read the list's children (`accessibilityRead`).
    private(set) var accessibilityReadAt: CFTimeInterval = 0
    private var hasRows = false
    /// The layout rows the last snapshot holds (`SidebarMetalWindow`).
    private(set) var held = SidebarMetalWindow(rows: 0..<0, top: 0, bottom: 0)
    /// An apply read the model again (`applied`): the rows whose drawing reads what changed lay out again (`rereadRows`).
    private var reread = false
    /// The inputs each workspace row was drawn with, and the whole list's (`SidebarMetalList+Reread`).
    var drawnInputs: [SidebarRowKey: Int] = [:]
    var drawnListInputs: Int?
    private var movingWindow = false
    /// True while the list patches what rows show in `displayed` (`patchingContent`).
    private var patchingContent = false
    /// The rows that draw sections as blocks (the top band, Pinned): their tiles take presses and drags themselves
    /// (`SidebarRegionView`), so they keep their views.
    private var blockKeys: [SidebarRowKey] = []
    private var flushObserver: MainRunLoopObserver?
    private var flushScheduled = false

    /// Whether the Metal list draws its frames on a render thread (`ListSurface.rendersOffMain`). Off: with it on, a fold
    /// on cmux23 showed no new frame for 450 to 490 ms inside the fold and 1.04 to 1.06 s in all (`nextDrawable`'s
    /// timeout), and a pose that scrolled back to the top kept the frame from before the scroll (r19, the first build
    /// with it; today's views and the main-thread renderer of r16 and earlier showed neither). A bench build turns it on
    /// with the launch argument `-CmuxMetalListRenderThread YES`, to compare both on one build.
    static var rendersOffMain: Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        return UserDefaults.standard.bool(forKey: "CmuxMetalListRenderThread")
        #else
        return false
        #endif
    }

    init?(list: SidebarListView) {
        let presenter = SidebarMetalPresenter()
        guard let view = MetalListView(presenter: presenter, motion: SidebarMetalMotion.motion(in: list.window)) else { return nil }
        self.list = list
        self.view = view
        view.surface.rendersOffMain = Self.rendersOffMain
        view.surface.presentsWithTransaction = !Self.rendersOffMain
        self.presenter = presenter
        presenter.owner = self
        images.onNew = { [weak view] key, image in view?.setImage(image, forKey: key) }
        view.surface.imageCacheLimits = SidebarMetalImages.viewLimits
        view.surface.imageProvider = { [weak self] key in self?.images.image(for: key) }
        images.onLost = { [weak self] in self?.picturesLost() }
        view.accessibilityListLabel = Strings.sidebarLabel
        view.autoresizingMask = [.width, .height]
        canvas.addSubview(view)
        shelf.alphaValue = 0
        shelf.frame = .zero
    }

    // MARK: Switch

    /// Attaches or detaches `list`'s Metal list to match the switch (`SidebarMetalSwitch`). Needs the list in its
    /// scroll view; `SidebarTunablesWatch` runs it again when `sidebar.metalList` changes. `on` overrides the switch
    /// (the old-and-Metal behavior tests run one case on both).
    static func sync(_ list: SidebarListView, on override: Bool? = nil) {
        SidebarTunablesWatch.shared.metalLists.add(list)
        let switchOn = SidebarMetalSwitch.isOn() || SidebarTunablesWatch.shared.metalForced.contains(list)
        let on = (override ?? switchOn) && list.enclosingScrollView != nil
        if on, list.metal == nil, let made = SidebarMetalList(list: list) {
            list.metal = made
            made.attach(to: list)
            list.realizeVisibleRows()
        } else if !on, let made = list.metal {
            made.detach(from: list)
            list.metal = nil
            list.realizeVisibleRows()
            list.reload(animated: false)
        }
    }

    /// Draws `list` with Metal (or as the switch says) from now on, whatever the switch: the list bench's own list.
    static func force(_ list: SidebarListView, _ on: Bool) {
        if on { SidebarTunablesWatch.shared.metalForced.add(list) } else { SidebarTunablesWatch.shared.metalForced.remove(list) }
        sync(list)
    }

    /// Puts the Metal view under the list's clip and the templates' shelf in the list, and draws the list now.
    private func attach(to list: SidebarListView) {
        guard let scroll = list.enclosingScrollView else { return }
        let clip = scroll.contentView
        canvas.frame = clip.frame
        canvas.autoresizingMask = [.width, .height]
        view.frame = canvas.bounds
        scroll.addSubview(canvas, positioned: .below, relativeTo: clip)
        // A long list's row contents stay cached across passes while Metal draws it (`RowContentCache`).
        list.model.rowContents.keepsTwoGenerations = true
        list.addSubview(shelf, positioned: .below, relativeTo: nil)
        // Once per run loop turn, ahead of AppKit's display pass and Core Animation's commit (order 2,000,000), so the
        // Metal rows and the list's own views (the card, the rename field) change in the same frame.
        flushObserver = MainRunLoopObserver(activities: .beforeWaiting, order: 1_000_000) { [weak self] _ in
            self?.runScheduledFlush()
            self?.drawAhead()
        }
        layoutDirty = true
        contentDirty = true
        flush()
    }

    /// Takes the Metal view and the shelf out and gives every row view its drawing back.
    private func detach(from list: SidebarListView) {
        flushObserver?.invalidate()
        flushObserver = nil
        list.model.rowContents.keepsTwoGenerations = false
        canvas.removeFromSuperview()
        shelf.removeFromSuperview()
        for sub in list.subviews where sub is SidebarRowView || sub is GroupLineView { sub.layer?.isHidden = sub.isHidden }
    }

    // MARK: Changes from the list

    /// A row drew a picture both caches had dropped: every row lays out again and draws its pictures anew.
    private func picturesLost() {
        contentDirty = true
        schedule()
    }

    /// `displayed` changed (its `didSet`).
    func displayedChanged() {
        guard !patchingContent else { return }
        layoutDirty = true
        schedule()
    }

    /// `body` changes only what `key`'s row of `displayed` shows (`SidebarRowIndex.patchRowsNow`): the row lays out
    /// again, and no snapshot is made, since a Metal row holds no content (`SidebarMetalRow`). A snapshot per streamed
    /// patch read every held row's geometry and lines again: n5000 stream CPU p95 old 4.0 ms, Metal 8.0 (cmux19).
    func patchingContent(of key: SidebarRowKey, _ body: () -> Void) {
        patchingContent = true
        body()
        patchingContent = false
        counters.contentPatches += 1
        rowsChanged([key])
    }

    /// An apply ran (`SidebarListView.apply`): its animation, and the model read again.
    func applied(animated: Bool) {
        pendingAnimated = animated
        reread = true
        schedule()
    }

    /// These rows' content changed in place (`SidebarRowIndex.reconfigure`, a selection, a rename, the hover).
    func rowsChanged(_ keys: [SidebarRowKey?]) {
        for case let key? in keys { changedRows.insert(key) }
        schedule()
    }

    /// Row states the list pushes to its views at once (`syncRowStates`, the end of every pointer gesture): the rows
    /// whose state changed. Every row on screen laid out again cost the fling over the list a frame of each row's
    /// layout (n50 over-list fling on cmux19: main thread 27 ms in that frame, CPU p95 old 21.1 ms, Metal 28.3).
    func statesChanged() {
        statesDirty = true
        schedule()
    }

    /// A drag hid rows (`suppressed`) or its look painted their marks (`showDragLook`): the rows hidden or shown again
    /// and the held rows whose hover or drop fill changed lay out again (`rowMarks`), not every row on screen.
    func marksChanged() { schedule() }

    /// A tunable the rows draw from changed (`SidebarTunablesWatch`): every row again.
    func lookChanged() {
        contentDirty = true
        schedule()
    }

    /// The clip scrolled: the Metal list shows the same rows.
    func clipMoved() {
        guard let list, let clip = list.enclosingScrollView?.contentView else { return }
        // The visible rows near an edge of the held ones: hold the rows around them now, before this frame draws, so
        // no frame shows a row the Metal list does not hold. The new window covers the clip, so this runs once.
        if !layoutDirty, !movingWindow, !held.covers(clip.bounds, count: list.displayed.rows.count) {
            movingWindow = true
            defer { movingWindow = false }
            counters.windowMoves += 1
            layoutDirty = true
            flush()
            return
        }
        view.engine.setOffset(Self.shownOffset(clip.bounds.minY, scale: clip.window?.backingScaleFactor ?? 2))
        view.setNeedsRedraw()
    }

    /// The scroll offset the list's views show at: AppKit places the list's layer on whole device pixels, so a clip
    /// between two (71,807.25 pt at 2x) shows its rows half a pixel up, and the Metal rows do the same.
    static func shownOffset(_ offset: CGFloat, scale: CGFloat) -> Double {
        guard scale > 0 else { return Double(offset) }
        return Double((offset * scale).rounded() / scale)
    }

    /// The clip's frame changed (a scroller style, the window's size).
    func clipResized() {
        guard let clip = list?.enclosingScrollView?.contentView, canvas.frame != clip.frame else { return }
        canvas.frame = clip.frame
        clipMoved()
    }

    /// An accessibility client (VoiceOver, a UI test, a password manager or window tool) read the list's children: the
    /// list realizes its row views as today, so it reads the same elements, labels and actions; they still draw nothing.
    /// They stay while VoiceOver runs or reads keep coming, and go `accessibilityHold` seconds after the last read
    /// (`releaseAccessibilityRows`).
    /// Regression: the first read realized the rows for good, so any client that once looked at the window left the
    /// Metal list doing today's per-row work as well as its own (verifier pass 1, item 9).
    func accessibilityRead() {
        accessibilityReadAt = CACurrentMediaTime()
        guard !realizesRows, let list else { return }
        realizesRows = true
        list.realizeVisibleRows()
        scheduleAccessibilityRelease()
    }

    /// How long the rows' views stay after an accessibility client's last read.
    static let accessibilityHold: CFTimeInterval = 10
    /// Whether VoiceOver runs (tests set it).
    static var voiceOverIsOn: () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }

    private func scheduleAccessibilityRelease() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.accessibilityHold) { [weak self] in
            self?.releaseAccessibilityRows()
        }
    }

    /// Gives the rows' views back once no client has read the list for `accessibilityHold` and VoiceOver is off;
    /// otherwise looks again later. Returns whether it gave them back.
    @discardableResult
    func releaseAccessibilityRows(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard realizesRows, let list else { return false }
        guard !Self.voiceOverIsOn(), now - accessibilityReadAt >= Self.accessibilityHold else {
            scheduleAccessibilityRelease()
            return false
        }
        realizesRows = false
        list.realizeVisibleRows()
        statesChanged()
        return true
    }

    // MARK: Flush

    var needsFlush: Bool { layoutDirty || contentDirty || reread || statesDirty || liveChanged || !changedRows.isEmpty }

    func schedule() {
        guard !flushScheduled else { return }
        flushScheduled = true
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func runScheduledFlush() {
        guard flushScheduled else { return }
        flushScheduled = false
        flush()
    }

    /// Hands the list's state to the Metal view: a new snapshot when the layout changed, the rows whose drawing changed
    /// laid out again, the clip's offset, and the list's row views emptied of their drawing.
    func flush() {
        guard needsFlush, let list else { return }
        counters.flushes += 1
        let started = CACurrentMediaTime()
        defer {
            let ms = (CACurrentMediaTime() - started) * 1_000
            counters.flushMs += ms
            counters.flushMsMax = max(counters.flushMsMax, ms)
        }
        let engine = view.engine
        let recheck = statesDirty || !changedRows.isDisjoint(with: keptKeys(list))
        if layoutDirty {
            layoutDirty = false
            let animated = (pendingAnimated ?? true) && hasRows
            pendingAnimated = nil
            applySnapshot(list, animated: animated)
            pruneLiveRows(list)
        }
        let hidden = list.suppressed.union(list.shownDrag?.hiddenKeys ?? [])
        var all = contentDirty
        var ids = Set(changedRows.map(SidebarMetalRow.id))
        if statesDirty {
            // `syncRowStates`: the rows whose selection, on-screen or drop marks changed (`rereadRows`, `rowMarks`).
            reread = true
            for key in hidden.symmetricDifference(lastHidden) { ids.insert(SidebarMetalRow.id(key)) }
        }
        let marks = rowMarks(list)
        for (key, mark) in marks where lastMarks[key] != mark { ids.insert(SidebarMetalRow.id(key)) }
        for key in lastMarks.keys where marks[key] == nil { ids.insert(SidebarMetalRow.id(key)) }
        lastMarks = marks
        if reread, !all {
            if let changed = rereadRows(list) { ids.formUnion(changed) } else { all = true }
        }
        contentDirty = false
        reread = false
        statesDirty = false
        liveChanged = false
        changedRows.removeAll()
        if all {
            looks.removeAll()
            lineLooks.removeAll()
            drawnInputs.removeAll()
            drawnListInputs = listInputs(list)
            engine.invalidateAllRows()
        } else if !ids.isEmpty {
            engine.invalidateRows(Array(ids))
        }
        keepDrawnInputs(for: list.displayed)
        lastHidden = hidden
        clipMoved()
        // A kept row with no view (the hover a scroll moved): its view alone, not another realize pass of the list
        // (the stuck header, the lines, the hover again), which the n5000 over-list fling ran twice a frame.
        if !realizesRows, keptKeys(list).contains(where: { list.rowViews[$0] == nil && list.displayed.row(for: $0) != nil }) {
            realizeKept()
        } else {
            hideRowViews(list)
        }
        if recheck { recheckKeptViews(list) }
    }

    /// A new snapshot of the held rows around the visible ones (`SidebarMetalWindow`), for a layout whose rows moved.
    private func applySnapshot(_ list: SidebarListView, animated: Bool) {
        let layout = list.displayed
        held = SidebarMetalWindow.around(list.enclosingScrollView?.contentView.bounds, in: layout)
        let snapshot = SidebarMetalSnapshot.make(list, window: held)
        hasRows = !layout.rows.isEmpty
        blockKeys = layout.rows.compactMap { if case .block = $0.key { $0.key } else { nil } }
        // With the change's own motion, begin time and the held rows' insets (`SidebarMetalList+Fold`).
        apply(snapshot, of: layout, in: list, animated: animated)
    }

    // MARK: Row views the list keeps

    /// The rows that keep a view while the Metal list draws: what a person can touch now.
    func keptKeys(_ list: SidebarListView) -> [SidebarRowKey] {
        [list.hoveredKey, list.selectedRowKey, list.inlineRename.session?.key,
         list.groupEditor.shownGroup.map(SidebarRowKey.group), list.stuckHeader?.key].compactMap { $0 } + blockKeys
            + liveInReach(list)
    }

    func keeps(_ key: SidebarRowKey) -> Bool { list.map { keptKeys($0).contains(key) } ?? false }

    /// Views for the kept rows that have none (`realizeVisibleRows`, whose rect is empty while Metal draws).
    func realizeKept() {
        guard let list else { return }
        for key in keptKeys(list) where !realizesRows && list.rowViews[key] == nil {
            guard let row = list.displayed.row(for: key) else { continue }
            let target = list.frame(for: row)
            let view = list.dequeue(key, rebinding: true)
            view.targetSize = target.size
            // A hover a scroll moved takes its view as the list's views take it in the scroll's tick: lit at once, no
            // fade and no marquee (`drawRow`). The hovered row's own view draws it (`drawsHoverWithItsView`).
            let followed = list.hoverFollowsScroll
            list.hoverFollowsScroll = followed || (key == list.hoveredKey && list.hoverSetByScroll)
            list.configure(view, row: row, animated: false)
            list.hoverFollowsScroll = followed
            if view.superview !== list { list.addSubview(view, positioned: .above, relativeTo: list.decorations) }
            RowMotion.place(view, at: target, opening: nil, hidden: list.suppressed.contains(key), in: list)
            list.rowViews[key] = view
        }
        hideRowViews(list)
    }

    /// The list's own row and line views draw nothing: the Metal list draws them. A view the drag lifted into its card,
    /// the stuck header (at its stuck place, over the rows) and anything not a row or a line still draw.
    func hideRowViews(_ list: SidebarListView) {
        let stuck = list.stuckHeader?.key
        for sub in list.subviews {
            let hide: Bool
            if let row = sub as? SidebarRowView {
                hide = row.key != stuck && !Self.drawsItself(row.key) && !liveRows.contains(row.key)
            } else if sub is GroupLineView {
                hide = true
            } else {
                continue
            }
            if sub.layer?.isHidden != hide { sub.layer?.isHidden = hide }
        }
    }

    /// Whether the Metal list leaves `key`'s whole slot empty: a block, a row the drag carries, the stuck header. A
    /// live row leaves only its row to its view; its group line slices draw (`SidebarMetalList+LiveRows`).
    func leavesSlot(_ key: SidebarRowKey, in list: SidebarListView) -> Bool {
        Self.drawsItself(key) || list.suppressed.contains(key) || list.ridesUnderCard(key) || list.stuckHeader?.key == key
    }

    /// A block (the top band, Pinned) keeps drawing with its own views: its tiles' active, hover and press looks live
    /// in its region, which takes their presses and drags itself.
    static func drawsItself(_ key: SidebarRowKey) -> Bool {
        if case .block = key { return true }
        return false
    }
}
