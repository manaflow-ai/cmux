#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import CmuxMetalList
public import CmuxMetalListCore

/// The sidebar list drawn with Metal under the list bench (renderer `metal`): the same list, model, document drag and
/// inputs as today's (``SidebarListBenchSubject``, which every change goes through), so the two runs differ only in
/// what draws the rows. What is on screen comes from the Metal list's last frame: a visible row the engine had no
/// drawing for is a blank slot (`ListFrame.blankRows`), a placed row is a drawn one.
@MainActor
public final class SidebarMetalListBenchSubject: ListBenchSubject {
    let base: SidebarListBenchSubject
    private var engineSeen = ListEngineCounters()
    private var deferredSeen = 0
    private var lostSeen = 0
    private var sparesSeen = (made: 0, taken: 0)
    /// What each recent frame made showed, by its serial (`ListSurface.frameSerial`): the screen check reads the one
    /// presented last.
    private var shown: [Int: ShownFrame] = [:]

    /// A frame's scroll offset and, by row id, whether the frame draws the row's own content (not a row its view draws,
    /// whose slot holds only its group-line slices) and how opaque.
    struct ShownFrame {
        var offset: Double
        var rows: [String: (content: Bool, opacity: CGFloat)]
    }

    /// The Metal subject over `base`'s list, or nil when that list draws with views.
    public static func wrapping(_ base: SidebarListBenchSubject) -> SidebarMetalListBenchSubject? {
        base.list.metal == nil ? nil : SidebarMetalListBenchSubject(base)
    }

    init(_ base: SidebarListBenchSubject) {
        self.base = base
        if let metal = base.list.metal {
            engineSeen = metal.view.engine.counters
            metal.view.surface.onFrameMade = { [weak self] serial, frame in self?.made(serial, frame) }
        }
    }

    private func made(_ serial: Int, _ frame: ListFrame) {
        guard let metal = base.list.metal, let list = metal.list else { return }
        let live = Set(metal.liveRows.map(SidebarMetalRow.id))
        var rows: [String: (content: Bool, opacity: CGFloat)] = [:]
        for row in frame.rows where row.index != nil {
            let content = !row.display.items.isEmpty && !live.contains(row.id)
                && !(row.row?.content(as: SidebarMetalRow.self).map { metal.leavesSlot($0.key, in: list) } ?? false)
            rows[row.id] = (content, row.opacity)
        }
        shown[serial] = ShownFrame(offset: frame.offset, rows: rows)
        shown[serial - 16] = nil
    }

    /// The frame on screen against the list's views: a visible slot neither fills is blank, one both fill is doubled
    /// (r19 over-list fling: a slot under the pointer showed nothing and the row "unread menu" showed twice, while the
    /// built frame counted no blank row). The frame on screen is the one presented with the views' last commit when
    /// frames go out in the transaction (`ListSurface.transactionSerial`), else the newest presented; the newest made
    /// before either. Regression: r21 (66c1ef3f) took the newest whose present callback had come back, which on cmux19's
    /// display (no present time) came after the next tick, so the check read the frame before the commit's and counted
    /// lag on 2185 of 2227 ticks of the n5000 over-list fling, the hover row doubled and entering rows blank.
    public func screenCheck() -> ListBenchScreen {
        guard let surface = base.list.metal?.view.surface else { return ListBenchScreen(blank: base.blankSlots()) }
        let onScreen = presentsWithCommit ? surface.transactionSerial : surface.presents.newestPresented
        return screenCheck(of: shown[onScreen] == nil ? surface.frameSerial : onScreen)
    }

    public func calledBackScreenCheck() -> ListBenchScreen {
        guard let surface = base.list.metal?.view.surface else { return ListBenchScreen(blank: base.blankSlots()) }
        let presented = surface.presents.newestPresented
        return screenCheck(of: shown[presented] == nil ? surface.frameSerial : presented)
    }

    /// The check against the frame of `serial` (one of the last 16 made; else today's subject's blank slots).
    func screenCheck(of serial: Int) -> ListBenchScreen {
        guard let metal = base.list.metal, let clip = base.list.enclosingScrollView?.contentView,
              let frame = shown[serial] else {
            return ListBenchScreen(blank: base.blankSlots())
        }
        var check = ListBenchScreen()
        var viewShown = false
        for row in base.rowsInView() {
            switch row.key {
            case .workspace, .group, .block: break
            default: continue
            }
            if base.list.suppressed.contains(row.key) { continue }
            let view = base.showsView(row.key)
            let drawn = frame.rows[SidebarMetalRow.id(row.key)].map { $0.content && $0.opacity > 0.01 } ?? false
            if view { viewShown = true }
            if !view, !drawn { check.blank += 1 }
            if view, drawn { check.doubled += 1 }
        }
        let offset = SidebarMetalList.shownOffset(clip.bounds.minY, scale: clip.window?.backingScaleFactor ?? 2)
        check.lagging = abs(frame.offset - offset) > 0.01
        check.viewLagging = check.lagging && viewShown
        return check
    }

    public var frameDue: Bool { base.list.metal?.view.surface.wantsFrame ?? false }
    public var madeSerial: Int { base.list.metal?.view.surface.frameSerial ?? 0 }
    public var presentsWithCommit: Bool {
        guard let surface = base.list.metal?.view.surface else { return false }
        return surface.presentsWithTransaction && !surface.rendersOffMain
    }
    public func beginPresents() { base.list.metal?.view.surface.presents.begin() }
    public func endPresents() -> ListPresentLog.Taken? { base.list.metal?.view.surface.presents.end() }

    public var renderer: String { "metal" }
    public var hostView: NSView { base.hostView }

    public func load(_ fixture: ListFixture) { base.load(fixture) }
    public func apply(_ changes: [ListUpdateScript.Change]) { base.apply(changes) }

    public var contentHeight: CGFloat { base.contentHeight }
    public var viewportHeight: CGFloat { base.viewportHeight }
    public var scrollOffset: CGFloat {
        get { base.scrollOffset }
        set { base.scrollOffset = newValue }
    }

    public func visibleGroups() -> [(id: String, collapsed: Bool)] { base.visibleGroups() }
    public func setGroup(_ id: String, collapsed: Bool) { base.setGroup(id, collapsed: collapsed) }
    public func visibleWorkspaces() -> [(id: String, pinned: Bool)] { base.visibleWorkspaces() }
    public func setPinned(_ id: String, pinned: Bool) { base.setPinned(id, pinned: pinned) }
    public func insert(_ workspace: ListFixture.Workspace, after: String?) { base.insert(workspace, after: after) }
    public func remove(_ id: String) { base.remove(id) }

    public func dragLift(_ id: String) -> Bool { base.dragLift(id) }
    public func dragMove(viewportY y: CGFloat) { base.dragMove(viewportY: y) }
    public func dragDrop() { base.dragDrop() }
    public func dragFinish() { base.dragFinish() }

    /// Visible rows the Metal list's last frame had no drawing for. The rows the views keep (hover, selection, rename,
    /// pinned tiles, the card) draw as views and count in today's subject's terms.
    public func blankSlots() -> Int {
        guard let metal = base.list.metal else { return base.blankSlots() }
        return metal.view.engine.lastFrame.blankRows
    }

    public func drawnRows() -> Int {
        guard let metal = base.list.metal else { return base.drawnRows() }
        return metal.view.engine.lastFrame.rows.reduce(0) { $0 + ($1.index == nil ? 0 : 1) }
    }

    /// Today's subject's counters (the list's own work, the views it still realizes) with the Metal list's: its flushes
    /// and template compiles, and the engine's layouts and frames since the last call.
    public func takeCounters() -> [String: Double] {
        var counters = base.takeCounters()
        guard let metal = base.list.metal else { return counters }
        let own = metal.counters
        metal.counters = SidebarMetalList.Counters()
        counters["metal.flushes"] = Double(own.flushes)
        counters["metal.rowsDrawn"] = Double(own.rowsDrawn)
        counters["metal.linesDrawn"] = Double(own.linesDrawn)
        counters["metal.rects"] = Double(own.rects)
        counters["metal.texts"] = Double(own.texts)
        counters["metal.pictures"] = Double(own.pictures)
        counters["metal.spinners"] = Double(own.spinners)
        counters["metal.dropped"] = Double(own.dropped)
        counters["metal.windowMoves"] = Double(own.windowMoves)
        counters["metal.contentPatches"] = Double(own.contentPatches)
        counters["metal.rowsDrawnAhead"] = Double(own.rowsDrawnAhead)
        counters["metal.framesWithCommit"] = Double(own.framesWithCommit)
        counters["metal.spinnerRows"] = Double(own.spinnerRows)
        counters["metal.spinnerChanges"] = Double(own.spinnerChanges)
        counters["metal.liveFallbacks"] = Double(own.liveFallbacks)
        counters["metal.drawMaxConfigureMs"] = own.drawMaxConfigureMs
        counters["metal.drawMaxSettleMs"] = own.drawMaxSettleMs
        counters["metal.drawMaxCompileMs"] = own.drawMaxCompileMs
        counters["metal.prewarmRows"] = Double(own.prewarmRows)
        counters["metal.prewarmMs"] = own.prewarmMs
        counters["metal.looksReplayed"] = Double(own.looksReplayed)
        counters["metal.looksRecorded"] = Double(own.looksRecorded)
        counters["metal.linesReplayed"] = Double(own.linesReplayed)
        counters["metal.framesDeferred"] = Double(metal.view.surface.framesDeferred - deferredSeen)
        deferredSeen = metal.view.surface.framesDeferred
        // Frames the render thread found no drawable for, and how long it waited for one: the screen shows no new
        // frame meanwhile, and the main thread's frame times do not show it (a fold on cmux23, r19: 1.06 s).
        counters["metal.framesLost"] = Double(metal.view.surface.framesLost - lostSeen)
        lostSeen = metal.view.surface.framesLost
        let waits = metal.view.surface.takeDrawableWaits()
        counters["metal.drawableWaitMaxMs"] = waits.longestMs
        counters["metal.drawableWaitsOver50"] = Double(waits.over50)
        counters["metal.flushMs"] = own.flushMs
        counters["metal.flushMsMax"] = own.flushMsMax
        counters["metal.drawMs"] = own.drawMs
        counters["metal.drawMsMax"] = own.drawMsMax
        counters["metal.looksHeldMB"] = Double(metal.looks.bytes) / 1_048_576
        counters["metal.templatesKept"] = Double(own.templatesKept)
        counters["metal.templatesRetaken"] = Double(own.templatesRetaken)
        counters["metal.templatesMade"] = Double(own.templatesMade)
        counters["metal.sparesMade"] = Double(metal.templates.sparesMade - sparesSeen.made)
        counters["metal.sparesTaken"] = Double(metal.templates.sparesTaken - sparesSeen.taken)
        counters["metal.sparesHeld"] = Double(metal.templates.spareCount)
        sparesSeen = (metal.templates.sparesMade, metal.templates.sparesTaken)
        let engine = metal.view.engine.counters
        counters["metal.engine.rowsLaidOut"] = Double(engine.rowsLaidOut - engineSeen.rowsLaidOut)
        counters["metal.engine.syncLayouts"] = Double(engine.syncLayouts - engineSeen.syncLayouts)
        counters["metal.engine.backgroundLayouts"] = Double(engine.backgroundLayouts - engineSeen.backgroundLayouts)
        counters["metal.engine.blankFrames"] = Double(engine.blankFrames - engineSeen.blankFrames)
        counters["metal.engine.frames"] = Double(engine.frames - engineSeen.frames)
        counters["metal.engine.snapshotsApplied"] = Double(engine.snapshotsApplied - engineSeen.snapshotsApplied)
        counters["metal.engine.heightsEstimated"] = Double(engine.heightsEstimated - engineSeen.heightsEstimated)
        counters["metal.imagesAdded"] = Double(metal.images.added)
        counters["metal.imagesOversize"] = Double(metal.images.oversize)
        counters["metal.imagesLost"] = Double(metal.images.lost)
        counters["metal.imagesHeld"] = Double(metal.images.held.count)
        counters["metal.imagesHeldMB"] = Double(metal.images.held.bytes) / 1_048_576
        counters["metal.viewImageEvictions"] = Double(metal.view.surface.imageCacheUsage.evictions)
        engineSeen = engine
        return counters
    }
}
#endif
