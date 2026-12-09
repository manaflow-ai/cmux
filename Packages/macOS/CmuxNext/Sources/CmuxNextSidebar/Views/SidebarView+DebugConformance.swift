#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxNextSettings

/// The list half of `debug.sidebar_conformance` (scripts/cmux-next/sidebar_conformance.py): what the list shows now
/// against a full rebuild from the model it draws. The app half (`DebugSidebarConformance`) compares the model's rows
/// with rows mapped fresh from the stores; this half follows a row from the model to the screen:
///
/// - `cache`: the list's row caches (`workspaces`, `groups`: what a row view and a group header are configured from)
///   against the model's rows and groups. A row patch that did not reach a cache shows here (a header's roll-up).
/// - `layout`: the shown layout (`displayed`: order, y, height, fold, counts, each row's content) against
///   `SidebarLayout.make` of the model now, as a full reload makes it. Skipped while a drag or a settle runs.
/// - `view`: each realized row view against itself configured again from the shown layout (the list's own
///   `configure`): its spoken label and value, whether it is an accessibility element, and the text its labels draw.
///   A view that changes when configured again was showing something a rebuild would not. Its frame is compared with
///   the row's frame too.
///
/// A check configures the realized views again, so a stale view is reported once and then shows what a rebuild
/// shows; the feed, the model and the caches are only read.
extension SidebarViewComponents {
    /// `{busy, rows, views, diff_count, diffs: [{level, key, field, shown, fresh}]}`: `diffs` holds the first `limit`.
    /// `fresh`: the window's sections mapped now from the stores (the app's pass into a feed of the check's own);
    /// the model's rows, groups and order are compared with them first (`rows`, `structure`).
    public func debugConformance(limit: Int = 40, fresh: [SidebarSection]? = nil) -> [String: Any] {
        var report = list.conformanceReport(limit: limit)
        guard let fresh else { return report }
        let model = SidebarListView.conformanceModelReport(shown: model.sections, fresh: fresh, limit: limit)
        var levels = report["levels"] as? [String: Int] ?? [:]
        for (level, n) in model.levels { levels[level, default: 0] += n }
        report["diffs"] = Array((model.diffs + (report["diffs"] as? [[String: Any]] ?? [])).prefix(limit))
        report["diff_count"] = model.count + (report["diff_count"] as? Int ?? 0)
        report["levels"] = levels
        report["model_rows"] = model.shownRows
        report["fresh_rows"] = model.freshRows
        report["groups"] = model.groups
        return report
    }

    /// The verbs of `debug.sidebar_conformance` that drive or read this window's list through its own methods:
    /// `scroll` (0...1) and `scroll_to` (a workspace id) scroll first and fall through to the check (nil);
    /// `drag {step, key, y}`, `drag_state`, `fold` (a fold row's key), `select {how, workspace}` and `viewport` answer.
    public func debugConformanceCommand(_ params: [String: JSONValue]) -> [String: Any]? {
        if let fraction = params["scroll"]?.doubleValue { _ = debugConformanceScroll(fraction: fraction) }
        if let id = params["scroll_to"]?.stringValue, debugConformanceScroll(toWorkspace: id) == nil { return ["error": "no row"] }
        if case let .object(drag)? = params["drag"] {
            return debugConformanceDrag(step: drag["step"]?.stringValue ?? "", key: drag["key"]?.stringValue, y: drag["y"]?.doubleValue)
        }
        if params["drag_state"]?.boolValue == true { return debugConformanceDragState() }
        if let key = params["fold"]?.stringValue { return ["toggled": debugConformanceToggleFold(key: key)] }
        if case let .object(select)? = params["select"], let id = select["workspace"]?.stringValue {
            return ["selection": debugConformanceSelect(select["how"]?.stringValue ?? "click", workspace: id)]
        }
        if params["viewport"]?.boolValue == true { return debugConformanceViewport() }
        return nil
    }

    /// `rows: true`: the shown rows (`keys` [id or row key] keeps those, `row_limit` caps them, default 400).
    public func debugConformanceShown(_ params: [String: JSONValue]) -> [[String: Any]]? {
        guard params["rows"]?.boolValue == true else { return nil }
        let keys = params["keys"]?.arrayValue.map { Set($0.compactMap(\.stringValue)) }
        return debugConformanceRows(keys: keys, limit: params["row_limit"]?.intValue ?? 400)
    }

    /// The shown rows for a capability check: every row's key, kind, frame, tree position and content, the
    /// workspace's or group's model fields, and what its view says and draws. `keys` (a workspace or group id, or a
    /// row key as `debug.sidebar_rows` prints it) keeps those rows only; `limit` caps the count.
    public func debugConformanceRows(keys: Set<String>?, limit: Int) -> [[String: Any]] {
        list.conformanceRows(keys: keys, limit: limit)
    }

    /// Scrolls the list so `fraction` (0 top, 1 bottom) of its scrollable height is at the top, as a wheel's last
    /// event leaves it; answers the clip's new origin y and the realized row views.
    public func debugConformanceScroll(fraction: Double) -> [String: Any] {
        let clip = scrollView.contentView
        let most = max(0, (scrollView.documentView?.frame.height ?? 0) - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: (most * CGFloat(min(1, max(0, fraction)))).rounded()))
        scrollView.reflectScrolledClipView(clip)
        list.realizeVisibleRows()
        return ["y": Double(clip.bounds.minY), "most": Double(most), "views": list.rowViews.count]
    }

    /// Scrolls the list so the row of workspace `id` is in view (its row's middle at the clip's middle); nil when
    /// the list shows no such row.
    public func debugConformanceScroll(toWorkspace id: String) -> [String: Any]? {
        guard let row = list.displayed.row(for: .workspace(WorkspaceID(id))) else { return nil }
        let clip = scrollView.contentView
        let most = max(0, (scrollView.documentView?.frame.height ?? 0) - clip.bounds.height)
        let y = min(most, max(0, row.y + row.height / 2 - clip.bounds.height / 2))
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y.rounded()))
        scrollView.reflectScrolledClipView(clip)
        list.realizeVisibleRows()
        return ["y": Double(clip.bounds.minY), "most": Double(most), "views": list.rowViews.count,
                "realized": list.rowViews[.workspace(WorkspaceID(id))] != nil]
    }
}

/// A row drag held through the path a pointer takes (`beginDrag`, `updateDrag`, `finishDrag`, `cancelDrag`), with the
/// app's own document drag, so the drop commits as a person's does. No event is posted: the list's drag methods run.
extension SidebarViewComponents {
    /// `step`: `lift` (presses the row of `key`, a workspace or group id, and lifts it), `move` (the pointer to list
    /// y `y`), `drop`, `cancel` (as Escape). Answers the drag's state after the step (`debugConformanceDragState`).
    public func debugConformanceDrag(step: String, key: String?, y: Double?) -> [String: Any] {
        switch step {
        case "lift":
            list.cancelDrag()
            if let landing = list.landing { list.finishLand(landing, then: nil) }
            guard let key, let row = list.displayed.row(for: .workspace(WorkspaceID(key))) ?? list.displayed.row(for: .group(GroupID(key))) else {
                return ["error": "no row"]
            }
            let frame = list.frame(for: row)
            let press = SidebarPress(key: row.key, point: NSPoint(x: frame.minX + 40, y: frame.midY))
            list.press = press
            list.beginDrag(press)
        case "move":
            guard let y else { return ["error": "no y"] }
            list.updateDrag(windowPoint: list.convert(NSPoint(x: (list.drag?.lift.frame.minX ?? 0) + 40, y: y), to: nil))
        case "drop": list.finishDrag()
        case "cancel": list.cancelDrag()
        default: break
        }
        return debugConformanceDragState()
    }

    /// The drag now: whether one is held, settling or landing, the rows it hides, the lifted card's frame, the open
    /// gap, its last drop probe's target, and the lifted views still in the list (none once a drag ended).
    public func debugConformanceDragState() -> [String: Any] {
        var state: [String: Any] = ["held": list.drag != nil, "settling": list.settling != nil, "landing": list.landing != nil,
                                    "busy": list.conformanceBusy, "suppressed": list.suppressed.map { "\($0)" }.sorted(),
                                    "hidden_views": list.rowViews.filter { $0.value.superview === list && !$0.value.isHidden && $0.value.alphaValue == 0 }.map { "\($0.key)" }.sorted()]
        if let drag = list.drag {
            state["hidden"] = drag.hiddenKeys.map { "\($0)" }.sorted()
            state["card"] = [Double(drag.lift.frame.minY), Double(drag.lift.frame.height)]
            if let target = drag.probe?.target { state["target"] = target }
            if let refusal = drag.probe?.refusal { state["refusal"] = refusal }
        }
        if let gap = list.displayed.gapY { state["gap"] = [Double(gap), Double(list.displayed.gapShift)] }
        return state
    }

    /// Toggles the fold row `key` (a "Done (N)", "Show N more" or status header row, as `debug.sidebar_conformance`
    /// prints its key) through the action its click and its accessibility press share; false when no such row shows.
    public func debugConformanceToggleFold(key: String) -> Bool {
        guard let row = list.displayed.rows.first(where: { "\($0.key)" == key }) else { return false }
        return SidebarFoldAction(list: list).toggle(row.key)
    }

    /// Selection as a Cmd-click (`toggle`), a Shift-click (`extend`) or a plain click (`click`) on workspace `id`
    /// makes it; answers the selected workspace ids in order.
    public func debugConformanceSelect(_ how: String, workspace id: String) -> [String] {
        let workspace = WorkspaceID(id)
        let order = list.displayed.rows.compactMap { row -> WorkspaceID? in if case let .workspace(id) = row.key { id } else { nil } }
        switch how {
        case "toggle": model.toggleSelection(workspace)
        case "extend": model.extendSelection(to: workspace, visibleOrder: order)
        default: model.click(workspace)
        }
        return model.orderedSelection.map(\.rawValue)
    }

    /// The list's viewport: the clip's origin y and height in list coordinates, and each realized row's key with its
    /// top on screen (list y minus the clip's origin), so a check reads whether a change off screen moved a shown row.
    public func debugConformanceViewport() -> [String: Any] {
        let clip = scrollView.contentView.bounds
        var rows: [[String: Any]] = []
        for idx in list.displayed.rows.indices { let row = list.displayed.resolvedRow(at: idx); guard row.maxY > clip.minY && row.y < clip.maxY else { continue }
            var entry: [String: Any] = ["key": "\(row.key)", "screen_y": Double(row.y - clip.minY), "height": Double(row.height)]
            if let view = list.rowViews[row.key], !view.isHidden {
                let shown = (view.layer?.presentation() ?? view.layer)?.frame ?? view.frame
                entry["view_screen_y"] = Double(shown.minY - clip.minY)
            }
            rows.append(entry)
        }
        return ["y": Double(clip.minY), "height": Double(clip.height), "rows": rows]
    }
}

/// A value as a check prints it: an optional's payload or `nil`, anything else as `String(describing:)`.
public func sidebarConformanceText(_ value: Any) -> String {
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
        guard let some = mirror.children.first else { return "nil" }
        return sidebarConformanceText(some.value)
    }
    return String(describing: value)
}

/// The stored fields of `value` by name, as text (`sidebarConformanceText`).
public func sidebarConformanceFields(_ value: Any) -> [String: String] {
    var fields: [String: String] = [:]
    // A row that keeps its fields in one shared storage (`SidebarWorkspace`'s box) is read through it.
    var mirror = Mirror(reflecting: value)
    while mirror.children.count == 1, let only = mirror.children.first, only.label == "box" || only.label == "fields" {
        mirror = Mirror(reflecting: only.value)
    }
    for child in mirror.children {
        guard let label = child.label else { continue }
        fields[label] = sidebarConformanceText(child.value)
    }
    return fields
}

/// The fields in which two values of one type differ: (name, a's text, b's text), by name.
public func sidebarConformanceFieldDiffs(_ a: Any, _ b: Any) -> [(field: String, a: String, b: String)] {
    let left = sidebarConformanceFields(a), right = sidebarConformanceFields(b)
    return Set(left.keys).union(right.keys).sorted().compactMap { name in
        let (x, y) = (left[name] ?? "<none>", right[name] ?? "<none>")
        return x == y ? nil : (name, x, y)
    }
}

/// ``sidebarConformanceFieldDiffs(_:_:)`` for two values known to be unequal: never empty. When no field's text
/// tells them apart (a field this reader cannot see into), the difference is reported whole, so two rows that are
/// not equal are never read as no diff.
public func sidebarConformanceUnequalDiffs(_ a: Any, _ b: Any) -> [(field: String, a: String, b: String)] {
    let named = sidebarConformanceFieldDiffs(a, b)
    return named.isEmpty ? [("(a field this check cannot name)", String(describing: a), String(describing: b))] : named
}

extension SidebarListViewComponents {
    private static func clip(_ text: String, _ count: Int = 400) -> String {
        text.count > count ? String(text.prefix(count)) + "…" : text
    }

    /// What a row view says and draws: its spoken label and value, whether it is an accessibility element, whether
    /// it is expanded (a disclosure), and the text of each shown label and each shown accessible child, in order.
    static func conformanceDigest(_ view: NSView) -> [String] {
        var parts: [String] = []
        parts.append("element=\(view.isAccessibilityElement())")
        if let label = view.accessibilityLabel(), !label.isEmpty { parts.append("label=\(label)") }
        if let value = view.accessibilityValue() { parts.append("value=\(sidebarConformanceText(value))") }
        if view.accessibilityRole() == .disclosureTriangle { parts.append("expanded=\(view.isAccessibilityExpanded())") }
        func walk(_ parent: NSView) {
            for child in parent.subviews where !child.isHidden {
                if let field = child as? NSTextField {
                    if !field.stringValue.isEmpty { parts.append("text=\(field.stringValue)") }
                } else if child.isAccessibilityElement(), let label = child.accessibilityLabel(), !label.isEmpty {
                    parts.append("child=\(label)")
                }
                walk(child)
            }
        }
        walk(view)
        return parts
    }

    /// The model's sections against sections mapped fresh: each row field by field (`rows`), each group's own fields
    /// and the order of sections, groups and rows (`structure`).
    static func conformanceModelReport(shown: [SidebarSection], fresh: [SidebarSection], limit: Int)
        -> (diffs: [[String: Any]], count: Int, levels: [String: Int], shownRows: Int, freshRows: Int, groups: Int) {
        var diffs: [[String: Any]] = []
        var count = 0
        var levels: [String: Int] = [:]
        func add(_ level: String, _ key: String, _ field: String, shown: String, fresh: String) {
            count += 1
            levels[level, default: 0] += 1
            guard diffs.count < limit else { return }
            diffs.append(["level": level, "key": key, "field": field, "shown": Self.clip(shown), "fresh": Self.clip(fresh)])
        }

        func table(_ sections: [SidebarSection]) -> (rows: [WorkspaceID: SidebarWorkspace], order: [String], groups: [GroupID: SidebarGroup], moved: Set<String>) {
            var rows: [WorkspaceID: SidebarWorkspace] = [:], order: [String] = [], groups: [GroupID: SidebarGroup] = [:]
            // What a document section holds (a pinned row, a pinned group and its members): it left the machine's list
            // on this side, so its place is compared on neither side (`moved` of both sides comes out of both orders).
            var moved: Set<String> = []
            for section in sections {
                // A document section (the top band, Pinned) is the model's projection of the layout document, laid
                // over the pass's sections after it: its rows are compared, its place is the layout level's.
                var listed = true
                if case .custom = section.kind { listed = false }
                if listed { order.append("section:\(section.id)") }
                for node in section.nodes {
                    switch node {
                    case let .workspace(row):
                        if listed { order.append("w:\(row.id.rawValue)") } else { moved.insert("w:\(row.id.rawValue)") }
                        if rows[row.id] == nil { rows[row.id] = row }
                    case let .group(group):
                        if listed { order.append("g:\(group.id.rawValue)") } else { moved.insert("g:\(group.id.rawValue)") }
                        var bare = group
                        bare.workspaces = []
                        groups[group.id] = bare
                        for row in group.workspaces {
                            if listed { order.append("w:\(row.id.rawValue)") } else { moved.insert("w:\(row.id.rawValue)") }
                            if rows[row.id] == nil { rows[row.id] = row }
                        }
                    case let .item(item): if listed { order.append("i:\(item.id)") } else { moved.insert("i:\(item.id)") }
                    }
                }
            }
            return (rows, order, groups, moved)
        }
        var (a, b) = (table(shown), table(fresh))
        let moved = a.moved.union(b.moved)
        if !moved.isEmpty { (a.order, b.order) = (a.order.filter { !moved.contains($0) }, b.order.filter { !moved.contains($0) }) }
        for (id, row) in a.rows {
            guard let made = b.rows[id] else {
                add("rows", id.rawValue, "listed", shown: "listed", fresh: "not listed")
                continue
            }
            // Archived and pinned-in-group are the model's marks from the sidebar document (`SidebarDocListing`),
            // written after the pass; the row's own mapping never sets them.
            var mapped = made
            (mapped.isArchived, mapped.isPinnedInGroup) = (row.isArchived, row.isPinnedInGroup)
            guard row != mapped else { continue }
            for diff in sidebarConformanceUnequalDiffs(row, mapped) { add("rows", id.rawValue, diff.field, shown: diff.a, fresh: diff.b) }
        }
        for id in b.rows.keys where a.rows[id] == nil { add("rows", id.rawValue, "listed", shown: "not listed", fresh: "listed") }
        for (id, group) in a.groups {
            guard let made = b.groups[id] else {
                add("structure", "group:\(id.rawValue)", "listed", shown: "listed", fresh: "not listed")
                continue
            }
            var mapped = made
            mapped.isArchived = group.isArchived // the document's mark, as a row's
            guard group != mapped else { continue }
            for diff in sidebarConformanceUnequalDiffs(group, mapped) { add("structure", "group:\(id.rawValue)", diff.field, shown: diff.a, fresh: diff.b) }
        }
        for id in b.groups.keys where a.groups[id] == nil { add("structure", "group:\(id.rawValue)", "listed", shown: "not listed", fresh: "listed") }
        if a.order != b.order {
            let at = zip(a.order, b.order).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.order.count, b.order.count)
            add("structure", "order", "at \(at) of \(a.order.count)/\(b.order.count)", shown: a.order.dropFirst(at).prefix(6).joined(separator: " "),
                fresh: b.order.dropFirst(at).prefix(6).joined(separator: " "))
        }
        return (diffs, count, levels, a.rows.count, b.rows.count, a.groups.count)
    }

    /// A drag, a settle or a held model change is running: the shown layout is not the model's, by design.
    var conformanceBusy: Bool {
        shownDrag != nil || external != nil || settling != nil || landing != nil || holdsModelChangeNow || !leaving.isEmpty
    }

    func conformanceReport(limit: Int) -> [String: Any] {
        var diffs: [[String: Any]] = []
        var count = 0
        var levels: [String: Int] = [:]
        func add(_ level: String, _ key: String, _ field: String, shown: String, fresh: String) {
            count += 1
            levels[level, default: 0] += 1
            guard diffs.count < limit else { return }
            diffs.append(["level": level, "key": key, "field": field, "shown": Self.clip(shown), "fresh": Self.clip(fresh)])
        }
        let busy = conformanceBusy
        // One table of the model's rows and groups (a per-row `model.workspace` walks the sections).
        var modelRows: [WorkspaceID: SidebarWorkspace] = [:]
        var modelGroups: [GroupID: SidebarGroup] = [:]
        for section in model.sections {
            for node in section.nodes {
                switch node {
                case let .workspace(row): if modelRows[row.id] == nil { modelRows[row.id] = row }
                case let .group(group):
                    modelGroups[group.id] = group
                    for row in group.workspaces where modelRows[row.id] == nil { modelRows[row.id] = row }
                case .item: break
                }
            }
        }
        // cache: what a view is configured from against the model.
        for row in displayed.rows {
            switch row.key {
            case let .workspace(id):
                guard let cached = workspaces[id], let live = modelRows[id], cached != live else { continue }
                for diff in sidebarConformanceUnequalDiffs(cached, live) {
                    add("cache", "\(row.key)", diff.field, shown: diff.a, fresh: diff.b)
                }
            case let .group(id):
                guard let cached = groups[id], let live = modelGroups[id], cached != live else { continue }
                var (a, b) = (cached, live)
                let members = a.workspaces.map(\.id) == b.workspaces.map(\.id)
                if !members {
                    add("cache", "\(row.key)", "members", shown: a.workspaces.map(\.id.rawValue).joined(separator: ","),
                        fresh: b.workspaces.map(\.id.rawValue).joined(separator: ","))
                } else {
                    for (x, y) in zip(a.workspaces, b.workspaces) where x != y {
                        for diff in sidebarConformanceUnequalDiffs(x, y) {
                            add("cache", "\(row.key)/\(x.id.rawValue)", diff.field, shown: diff.a, fresh: diff.b)
                        }
                    }
                }
                (a.workspaces, b.workspaces) = ([], [])
                for diff in sidebarConformanceFieldDiffs(a, b) { add("cache", "\(row.key)", diff.field, shown: diff.a, fresh: diff.b) }
            default: break
            }
        }
        // layout: the shown layout against a full layout of the model now.
        if !busy {
            let fresh = SidebarLayout.make(sections: listSections, metrics: metrics, options: options(includeGap: true))
            if displayed.rows.count != fresh.rows.count {
                add("layout", "list", "row_count", shown: "\(displayed.rows.count)", fresh: "\(fresh.rows.count)")
                let shownKeys = Set(displayed.rows.map(\.key)), freshKeys = Set(fresh.rows.map(\.key))
                for key in shownKeys.subtracting(freshKeys).prefix(8) { add("layout", "\(key)", "listed", shown: "listed", fresh: "not listed") }
                for key in freshKeys.subtracting(shownKeys).prefix(8) { add("layout", "\(key)", "listed", shown: "not listed", fresh: "listed") }
            } else {
                for idx in displayed.rows.indices { let shown = displayed.resolvedRow(at: idx), made = fresh.rows[idx]; guard shown != made else { continue }
                    if shown.key != made.key {
                        add("layout", "\(shown.key)", "order", shown: "\(shown.key)", fresh: "\(made.key)")
                        continue
                    }
                    var (a, b) = (shown, made)
                    if let x = a.content, let y = b.content, x != y {
                        for diff in sidebarConformanceUnequalDiffs(x, y) { add("layout", "\(shown.key)", "content." + diff.field, shown: diff.a, fresh: diff.b) }
                    } else if (a.content == nil) != (b.content == nil) {
                        add("layout", "\(shown.key)", "content", shown: a.content == nil ? "nil" : "some", fresh: b.content == nil ? "nil" : "some")
                    }
                    (a.content, b.content) = (nil, nil)
                    for diff in sidebarConformanceFieldDiffs(a, b) { add("layout", "\(shown.key)", diff.field, shown: diff.a, fresh: diff.b) }
                }
            }
            if abs(displayed.totalHeight - fresh.totalHeight) > 0.5 {
                add("layout", "list", "total_height", shown: "\(displayed.totalHeight)", fresh: "\(fresh.totalHeight)")
            }
        }
        // view: each realized view against itself configured again.
        var checked = 0
        for (key, view) in rowViews where !view.isHidden && view.superview === self {
            if case .block = key { continue }
            guard let row = displayed.row(for: key) else {
                if !busy { add("view", "\(key)", "listed", shown: "a view", fresh: "no row") }
                continue
            }
            checked += 1
            let before = Self.conformanceDigest(view)
            configure(view, row: row, animated: false)
            let after = Self.conformanceDigest(view)
            if before != after {
                let gone = before.filter { !after.contains($0) }, came = after.filter { !before.contains($0) }
                add("view", "\(key)", "digest", shown: gone.joined(separator: " | "), fresh: came.joined(separator: " | "))
            }
            if !busy {
                let wanted = frame(for: row)
                if abs(view.frame.minY - wanted.minY) > 0.5 || abs(view.frame.height - wanted.height) > 0.5 {
                    add("view", "\(key)", "frame", shown: "\(view.frame)", fresh: "\(wanted)")
                }
            }
        }
        return ["busy": busy, "rows": displayed.rows.count, "views": checked, "diff_count": count, "levels": levels, "diffs": diffs,
                "total_height": Double(displayed.totalHeight)]
    }

    private static func kind(_ key: SidebarRowKey) -> String {
        switch key {
        case .section: "section"
        case .group: "group"
        case .workspace: "workspace"
        case .emptySection: "emptySection"
        case .emptyGroup: "emptyGroup"
        case .folder: "folder"
        case .status: "status"
        case .item: "item"
        case .block: "block"
        case .doneFold: "doneFold"
        case .showMore: "showMore"
        case .listHeader: "listHeader"
        }
    }

    private static func id(_ key: SidebarRowKey) -> String {
        switch key {
        case let .workspace(id): id.rawValue
        case let .group(id), let .emptyGroup(id): id.rawValue
        case let .section(id), let .emptySection(id): "\(id)"
        case let .item(id), let .block(id): id
        default: "\(key)"
        }
    }

    func conformanceRows(keys: Set<String>?, limit: Int) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for index in displayed.rows.indices {
            let row = displayed.resolvedRow(at: index); let id = Self.id(row.key), text = "\(row.key)"
            if let keys, !keys.contains(id), !keys.contains(text) { continue }
            guard out.count < limit else { break }
            var entry: [String: Any] = [
                "index": index, "key": text, "kind": Self.kind(row.key), "id": id, "y": Double(row.y), "height": Double(row.height),
                "section": "\(row.section)", "group": (row.group?.rawValue as Any?) ?? NSNull(), "depth": row.depth, "collapsed": row.isCollapsed,
                "child_count": row.childCount, "sibling_index": row.siblingIndex, "stands_for_group": row.standsForGroup,
            ]
            if let content = row.content { entry["content"] = sidebarConformanceFields(content) }
            if case let .workspace(workspace) = row.key, let cached = workspaces[workspace] { entry["workspace"] = sidebarConformanceFields(cached) }
            if case let .group(group) = row.key, let cached = groups[group] ?? model.group(group) {
                var fields = sidebarConformanceFields(cached)
                fields["workspaces"] = cached.workspaces.map(\.id.rawValue).joined(separator: ",")
                fields["unread_total"] = "\(cached.unreadTotal)"
                fields["status_roll_up"] = sidebarConformanceText(cached.statusRollUp(collapsed: row.isCollapsed))
                fields["aggregate_activity"] = sidebarConformanceText(cached.aggregateActivity)
                entry["group_fields"] = fields
            }
            if let view = rowViews[row.key], !view.isHidden {
                let frame = view.frame
                entry["view"] = ["digest": Self.conformanceDigest(view), "selected": view.isSelected,
                                 "frame": [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)]] as [String: Any]
            }
            out.append(entry)
        }
        return out
    }
}
#endif
