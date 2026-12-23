#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxMetalListCore

/// Today's sidebar list (`SidebarListView` in a `SidebarView`) under the list bench, renderer `old`, in the bench's own
/// window and model (``SidebarListBenchHost``).
///
/// It feeds the model the way the app does below its row writer (`SidebarRows`): a structural change is
/// `SidebarModel.setSections` (with the layout's Pinned section and the pinned tiles' info, as the sidebar document
/// hands them over), a row's new content is `patchWorkspaces` (a set when it moves rows), a fold is
/// `setGroupCollapsed`. Changes a person asks for (a fold,
/// a pin, a new or closed workspace, a drop) note the user's intent first, as a click does, so the list animates
/// them; the stream's changes are an agent's and show in place. The drag runs the list's own drag path (press, lift,
/// `updateDrag` with autoscroll, `finishDrag`, the landing) with a document drag whose drop moves the row in the
/// bench's document on the next turn, as the document's reply would. The stub has no `SidebarDocStore`, so the list
/// sees no intent sent: its card goes back to its source slot as for a refused drop, and the moved row arrives one
/// commit later as a set (the app's card settles into the new slot instead). `dropSettled` (0 here) says so.
@MainActor
public final class SidebarListBenchSubject: ListBenchSubject {
    public let renderer = "old"
    let sidebar: SidebarView
    var document = SidebarBenchDocument(ListFixture.named("empty") ?? .make(count: 0))
    private let baseLayout: SidebarLayoutDocument
    private let baseInfo: [LayoutItemID: SidebarItemInfo]
    private var liftX: CGFloat = 0
    /// After a drop: 1 when the list held the drop's look to settle (a document took it), 0 when it let go.
    private var dropSettled: Double?

    var model: SidebarModel { sidebar.model }
    var list: SidebarListView { sidebar.list }
    var clip: NSClipView { sidebar.scrollView.contentView }
    public var hostView: NSView { sidebar }

    public init(sidebar: SidebarView) {
        self.sidebar = sidebar
        baseLayout = sidebar.model.layout
        baseInfo = sidebar.model.itemInfo
        // The app's document drag, with the document's work stubbed: pins draw in the list (its blocks) and a drag
        // takes the document path (`updateDocDrag`), as on the app's sidebar document.
        sidebar.model.docDrag = SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): id.rawValue
            case let .group(id): id.rawValue
            default: nil
            }
        }, section: { String(describing: $0) }, begin: { _ in [:] }, drop: { [weak self] items, target in
            // The document's reply arrives after the drop's frame, as the store's does.
            self?.list.afterFrameCommit { [weak self] in self?.dropped(items, target) }
        })
        // A change shows whether or not the host Mac's pointer rests over the list.
        sidebar.list.pointerIsOverList = { _ in false }
    }

    // MARK: Showing

    public func load(_ fixture: ListFixture) {
        if list.drag != nil { list.cancelDrag() }
        document = SidebarBenchDocument(fixture)
        show()
    }

    /// Shows the document: pins and their tiles first (the band), then the rows.
    func show() {
        model.layout = document.layout(over: baseLayout)
        model.itemInfo = document.itemInfo(over: baseInfo)
        model.setSections(document.sections)
    }

    public func apply(_ changes: [ListUpdateScript.Change]) {
        var rows: [SidebarWorkspace] = []
        for change in changes {
            guard let workspace = document.apply(change) else { continue }
            if workspace.pinned {
                model.itemInfo[SidebarBenchDocument.itemID(workspace.id)] = SidebarBenchDocument.info(workspace)
            } else {
                rows.append(SidebarBenchDocument.row(workspace))
            }
        }
        // As `SidebarRows.patch`: in place, or a set when the change moves rows.
        if !model.patchWorkspaces(rows) { model.setSections(document.sections) }
    }

    // MARK: Scrolling

    public var contentHeight: CGFloat { list.frame.height }
    public var viewportHeight: CGFloat { clip.bounds.height }
    public var scrollOffset: CGFloat {
        get { clip.bounds.minY }
        set {
            let top = max(0, min(newValue, contentHeight - viewportHeight))
            guard abs(top - clip.bounds.minY) > 0.01 else { return }
            // As the drag's autoscroll moves it: the clip's bounds change realizes the rows in view at once.
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: top))
            sidebar.scrollView.reflectScrolledClipView(clip)
        }
    }

    /// The layout rows that reach into the visible rect, with their frames.
    func visibleRows() -> [(row: SidebarRow, frame: NSRect)] {
        let visible = clip.bounds
        return list.displayed.rowIndices(from: visible.minY, to: visible.maxY).compactMap { index in
            let row = list.displayed.rows[index]
            let frame = list.frame(for: row)
            return frame.height >= 1 && frame.intersects(visible) ? (row, frame) : nil
        }
    }

    /// The rows whose vertical extent meets the viewport, read from the layout alone: the per-tick checks below run on
    /// every frame, and a row's full frame (`frame(for:)`, through the list's row geometry) costs them most of their time.
    func rowsInView() -> [SidebarRow] {
        let visible = clip.bounds
        return list.displayed.rowIndices(from: visible.minY, to: visible.maxY).compactMap { index in
            let row = list.displayed.rows[index]
            return row.height >= 1 && row.y < visible.maxY && row.y + row.height > visible.minY ? row : nil
        }
    }

    // MARK: Folds, pins, inserts

    public func visibleGroups() -> [(id: String, collapsed: Bool)] {
        visibleRows().compactMap { entry in
            guard case let .group(id) = entry.row.key else { return nil }
            return (id.rawValue, list.groups[id]?.isCollapsed ?? false)
        }
    }

    public func setGroup(_ id: String, collapsed: Bool) {
        document.setCollapsed(id, collapsed)
        model.noteUserIntent()
        _ = model.setGroupCollapsed(GroupID(id), collapsed)
    }

    public func visibleWorkspaces() -> [(id: String, pinned: Bool)] {
        visibleRows().compactMap { entry in
            guard case let .workspace(id) = entry.row.key else { return nil }
            return (id.rawValue, false)
        }
    }

    public func setPinned(_ id: String, pinned: Bool) {
        document.setPinned(id, pinned)
        model.noteUserIntent()
        show()
    }

    public func insert(_ workspace: ListFixture.Workspace, after: String?) {
        document.insert(workspace, after: after)
        model.noteUserIntent()
        model.setSections(document.sections)
    }

    public func remove(_ id: String) {
        document.remove(id)
        model.noteUserIntent()
        model.setSections(document.sections)
    }

    // MARK: Drag

    public func dragLift(_ id: String) -> Bool {
        dragFinish()
        guard let row = list.displayed.row(for: .workspace(WorkspaceID(id))) else { return false }
        let frame = list.frame(for: row)
        let press = SidebarPress(key: row.key, point: NSPoint(x: frame.minX + 40, y: frame.midY))
        liftX = press.point.x
        model.noteUserIntent()
        list.press = press
        list.beginDrag(press)
        return list.drag != nil
    }

    public func dragMove(viewportY y: CGFloat) {
        guard list.drag != nil else { return }
        // A pointer held still on the screen: a point in the list that follows the scroll.
        list.updateDrag(windowPoint: list.convert(NSPoint(x: liftX, y: clip.bounds.minY + y), to: nil))
    }

    public func dragDrop() {
        guard list.drag != nil else { return }
        model.noteUserIntent()
        list.finishDrag()
        dropSettled = list.settling == nil ? 0 : 1
    }

    public func dragFinish() {
        if list.drag != nil { list.cancelDrag() }
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        list.abandonSettle()
        list.press = nil
    }

    /// The drop's document reply: the row moves where the list dropped it.
    private func dropped(_ items: [String], _ target: SidebarDocTarget) {
        let groups: Set<String> = Set(document.groups.map { (group: ListFixture.Group) -> String in group.id })
        let group = target.parent.flatMap { groups.contains($0) ? $0 : nil }
        for item in items where document.workspace(item) != nil {
            document.move(item, group: group, before: target.before, after: target.after)
        }
        model.noteUserIntent()
        show()
    }

    // MARK: Frame checks

    public func blankSlots() -> Int {
        var blank = 0
        for row in rowsInView() {
            switch row.key {
            case .workspace, .group, .block: break
            default: continue
            }
            if list.suppressed.contains(row.key) { continue }
            if !showsView(row.key) { blank += 1 }
        }
        return blank
    }

    /// Whether `key`'s row view shows: in the list, not hidden (the Metal list hides the views it draws by their layer)
    /// and not faded out.
    func showsView(_ key: SidebarRowKey) -> Bool {
        guard let view = list.rowViews[key], view.superview != nil, !view.isHidden, view.alphaValue > 0.01 else { return false }
        return view.layer?.isHidden != true
    }

    public func drawnRows() -> Int {
        rowsInView().reduce(0) { count, row in count + (list.rowViews[row.key]?.superview != nil ? 1 : 0) }
    }

    public func takeCounters() -> [String: Double] {
        var counters: [String: Double] = [:]
        let work = list.listWork.take()
        counters["rowsConfigured"] = Double(work.rowsConfigured)
        counters["rowsLaidOut"] = Double(work.rowsLaidOut)
        counters["itemsWalked"] = Double(work.itemsWalked)
        counters["rowViewsAlive"] = Double(list.rowViews.count)
        if let dropSettled { counters["dropSettled"] = dropSettled }
        dropSettled = nil
        for (key, value) in SidebarPerfCounters.report(reset: true) where value != 0 { counters["sidebar." + key] = Double(value) }
        return counters
    }
}
#endif
