#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxMetalListCore

/// The still states of the list (`debug.list_bench {pose}`): the pixel "before" shots a Metal list must match. Each
/// pose shows its fixture from the top, then its state, with no motion (it is the state, not a change into it), and
/// answers the window's and the list's geometry so a capture can aim a real pointer (hover) and crop.
///
/// States: `groups` (n50 scrolled past the pins to its groups), `pins` (n50 at the top: the Pinned band and the first
/// groups), `collapsed` (n50 with its first two open groups folded), `badges` (n50 scrolled to rows with unread
/// counts, spinners, needs-you, failed and done), `selection` (n50, one row selected), `hover` (n50; the answer's
/// `hover_point` is the row a real pointer should rest on), `drag` (n50, a row lifted and held mid-list),
/// `rename` (n50, a row's inline rename open), `empty`, `n5000` (scrolled to the middle). `release` ends a held drag
/// or rename.
public extension SidebarListBenchSubject {
    static let poses = ["groups", "pins", "collapsed", "badges", "selection", "hover", "drag", "rename", "empty", "n5000"]

    func pose(_ state: String) -> [String: Any] {
        dragFinish()
        sidebar.window?.makeFirstResponder(nil) // focus-route: a pose ends the last pose's inline rename in the bench's own window; no person's focus moves
        if state == "release" { return geometry() }
        let name: String = state == "empty" || state == "n5000" ? state : "n50"
        if let fixture: ListFixture = ListFixture.named(name) { load(fixture) }
        sidebar.renderNow()
        list.layoutSubtreeIfNeeded()
        scrollOffset = 0
        let answer: [String: Any] = poseState(state)
        sidebar.renderNow()
        list.layoutSubtreeIfNeeded()
        return answer.merging(geometry()) { mine, _ in mine }
    }

    private func poseState(_ state: String) -> [String: Any] {
        switch state {
        case "groups": poseGroups()
        case "collapsed": poseCollapsed()
        case "badges": poseBadges()
        case "selection": return poseSelection()
        case "hover": return poseHover()
        case "drag": return poseDrag()
        case "rename": return poseRename()
        case "n5000": scrollOffset = (contentHeight - viewportHeight) / 2
        default: break
        }
        return [:]
    }

    private static func isGroup(_ key: SidebarRowKey) -> Bool {
        if case .group = key { return true }
        return false
    }

    private static func workspaceID(_ key: SidebarRowKey) -> WorkspaceID? {
        if case let .workspace(id) = key { return id }
        return nil
    }

    private func poseGroups() {
        let rows: [(row: SidebarRow, frame: NSRect)] = visibleRows()
        if let first = rows.first(where: { Self.isGroup($0.row.key) }) { scrollOffset = first.frame.minY }
    }

    private func poseCollapsed() {
        let open: [(id: String, collapsed: Bool)] = visibleGroups().filter { !$0.collapsed }
        for group in open.prefix(2) {
            document.setCollapsed(group.id, true)
            _ = model.setGroupCollapsed(GroupID(group.id), true) // no intent noted: the fold shows at once
        }
    }

    private func poseBadges() {
        let needsYou: ListFixture.Status = .needsYou
        let rows: [ListFixture.Workspace] = document.workspaces
        guard let wanted: ListFixture.Workspace = rows.first(where: { !$0.pinned && $0.status == needsYou }),
              let row = list.displayed.row(for: .workspace(WorkspaceID(wanted.id))) else { return }
        let middle: CGFloat = list.frame(for: row).midY
        scrollOffset = max(0, middle - viewportHeight / 2)
    }

    private func poseSelection() -> [String: Any] {
        guard let id: String = visibleWorkspaces().dropFirst(2).first?.id else { return [:] }
        model.selectedItem = .workspace(WorkspaceID(id))
        model.selection = [WorkspaceID(id)]
        return ["selected": id]
    }

    private func poseHover() -> [String: Any] {
        let rows: [(row: SidebarRow, frame: NSRect)] = visibleRows()
        guard let entry = rows.dropFirst(3).first(where: { Self.workspaceID($0.row.key) != nil }),
              let id: WorkspaceID = Self.workspaceID(entry.row.key) else { return [:] }
        let point: NSPoint = list.convert(NSPoint(x: entry.frame.midX, y: entry.frame.midY), to: nil)
        return ["hover_point": windowTopLeft(point), "hovered": id.rawValue]
    }

    private func poseDrag() -> [String: Any] {
        guard let id: String = visibleWorkspaces().dropFirst(2).first?.id, dragLift(id) else { return [:] }
        dragMove(viewportY: viewportHeight * 0.55)
        return ["dragged": id]
    }

    private func poseRename() -> [String: Any] {
        guard let id: String = visibleWorkspaces().dropFirst(2).first?.id else { return [:] }
        sidebar.beginRename(workspace: WorkspaceID(id))
        return ["renaming": id]
    }

    /// The window (points, screen) and the list's visible rect in window points from the window's top left.
    private func geometry() -> [String: Any] {
        guard let window = sidebar.window else { return [:] }
        let listRect = list.convert(clip.bounds, to: nil)
        let topLeft = windowTopLeft(NSPoint(x: listRect.minX, y: listRect.maxY))
        return [
            "window_number": window.windowNumber,
            "window": ["x": window.frame.minX, "y": window.frame.minY, "width": window.frame.width, "height": window.frame.height],
            "content": ["width": window.contentLayoutRect.width, "height": window.contentLayoutRect.height],
            "scale": window.backingScaleFactor,
            "sidebar_width": sidebar.frame.width,
            "list": ["x": topLeft[0], "y": topLeft[1], "width": listRect.width, "height": listRect.height],
            "appearance": window.effectiveAppearance.name.rawValue,
            "scroll": scrollOffset, "content_height": contentHeight,
            "rows": topRowStates(),
            "shown_views": shownRowViews(),
            "shelf_alpha": list.metal.map { [Double($0.shelf.alphaValue), Double($0.shelf.layer?.opacity ?? -1)] } ?? [],
            "metal_frame": metalFrameState(),
        ]
    }

    /// Every row view under the list that shows in the window (its view and layer not hidden, not transparent), listed
    /// or not in `rowViews`, and the layer it stands in: a still that differs between the lists names what draws.
    private func shownRowViews() -> [[String: Any]] {
        var found: [[String: Any]] = []
        var pending: [NSView] = list.subviews
        while let next = pending.popLast() {
            if next === list.metal?.shelf { continue } // the templates, at alpha 0 (`shelf_alpha`)
            guard let row = next as? SidebarRowView else {
                pending.append(contentsOf: next.subviews)
                continue
            }
            guard !row.isHiddenOrHasHiddenAncestor, row.layer?.isHidden != true, row.alphaValue > 0 else { continue }
            found.append(["key": String(describing: row.key), "y": row.frame.minY, "listed": list.rowViews[row.key] === row,
                          "super": row.superview.map { "\(type(of: $0))" } ?? "-", "z": row.layer?.zPosition ?? 0])
        }
        return found
    }

    /// The first rows' drawing state, for a still that differs between the lists: which row is stuck, hovered or
    /// selected, whether its own view shows, and whether the Metal list leaves its slot to the view or draws it.
    private func topRowStates() -> [[String: Any]] {
        let frame = list.metal?.view.engine.lastFrame
        return list.displayed.rows.prefix(4).map { row in
            var state: [String: Any] = [
                "key": String(describing: row.key), "y": row.y, "collapsed": row.isCollapsed,
                "stuck": list.stuckHeader?.key == row.key, "hovered": list.hoveredKey == row.key,
                "selected": list.selectedRowKey == row.key,
            ]
            if let view = list.rowViews[row.key] {
                state["view"] = ["hidden": view.isHidden, "layerHidden": view.layer?.isHidden ?? true,
                                 "alpha": view.alphaValue, "z": view.layer?.zPosition ?? 0, "y": view.frame.minY]
            }
            if let metal = list.metal {
                let placed = frame?.rows.first { $0.id == SidebarMetalRow.id(row.key) }
                let drawn = (placed?.display.items ?? []).map { item in
                    "\(item.kind) \(Int(item.frame.width))x\(Int(item.frame.height)) "
                        + String(format: "%.3f,%.3f,%.3f,%.3f", item.color.r, item.color.g, item.color.b, item.color.a)
                }
                state["metal"] = ["hides": metal.leavesSlot(row.key, in: list), "live": metal.liveRows.contains(row.key), "placed": placed != nil,
                                  "items": placed?.display.items.count ?? -1, "y": placed.map { Double($0.origin.y) } ?? -1,
                                  "drawn": drawn, "offset": frame?.offset ?? -1]
            }
            return state
        }
    }

    /// A window point (bottom-left origin) from the window frame's top left.
    private func windowTopLeft(_ point: NSPoint) -> [Double] {
        guard let window = sidebar.window else { return [point.x, point.y] }
        return [point.x, window.frame.height - point.y]
    }
}
#endif
