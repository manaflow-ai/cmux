import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation

// The checks of `SidebarReloadEquivalenceTests`. They read the long-lived list and change nothing in it or its model:
// a check's layout is made with caches of its own, the one piece of model state reading the layout options writes
// (`revealedMembers`) is put back, and the sidebar's counters are not counted while a check runs.
extension ReloadEquivHarness {
    /// A difference of y or height under this is float rounding (a splice moves rows by a difference of heights, a
    /// full layout sums them): counted in `roundingOnly`, not failed. Every other field is compared exactly.
    static let layoutEpsilon: CGFloat = 0.01
    /// A row view is at its row's frame within this (a spring's last step).
    static let frameEpsilon: CGFloat = 0.5

    static func near(_ a: NSRect, _ b: NSRect) -> Bool {
        abs(a.minX - b.minX) <= frameEpsilon && abs(a.minY - b.minY) <= frameEpsilon
            && abs(a.width - b.width) <= frameEpsilon && abs(a.height - b.height) <= frameEpsilon
    }

    static func clip(_ text: String, _ count: Int = 300) -> String {
        text.count > count ? String(text.prefix(count)) + "…" : text
    }

    var clipOrigin: NSPoint { list.enclosingScrollView?.contentView.bounds.origin ?? .zero }

    // MARK: After every operation

    /// The checks after an operation, or part way through one. `settled`: wait for the rows' motion to end, then
    /// check the row views too; false checks the layout and its index at once, mid-motion.
    func verify(_ stage: String, settled: Bool = true) async -> String? {
        if settled, let late = await settle() { return "\(stage): \(late)" }
        pauseCounting()
        defer { resumeCounting() }
        checks += 1
        if let failure = checkLayout() ?? checkIndex() ?? (settled ? checkViews() : nil) { return "\(stage): \(failure)" }
        return nil
    }

    /// Lets the turn's queued work run, then waits until the rows' motion is over: every realized view at its row's
    /// frame and no row still on its way out (`motion`). This is how rows still leaving are excepted from the view
    /// check: it runs only after they are gone. Without motion (Reduce Motion, every operation but the animated one)
    /// the change showed in its own turn and nothing waits. With motion on, a spring writes a row's frame on each
    /// display frame, so the wait ends when the frames are the rows'; an animated scroll moves the clip with every
    /// view at its frame, so the list must also be quiet twice, 50 ms apart, with the clip where it was.
    func settle() async -> String? {
        await Self.turn(window)
        let deadline = ContinuousClock.now + .seconds(10)
        let needed = Motion.reduceMotionOverride == false ? 2 : 1
        var quiet = 0
        var origin = clipOrigin
        while true {
            let moving = motion()
            let here = clipOrigin
            quiet = moving == nil && here == origin ? quiet + 1 : 0
            origin = here
            if quiet >= needed { return nil }
            guard ContinuousClock.now < deadline else {
                return "the rows' motion did not end in 10 s: \(moving ?? "the list still scrolls")"
            }
            try? await Task.sleep(for: .milliseconds(moving == nil ? 50 : 16))
            await Self.turn(window)
        }
    }

    /// What still moves, or nil at rest: a row that fades, a shown row view the list no longer tracks (a closed row
    /// on its way out; a parked or spare view is hidden), or a realized view not yet at its row's frame.
    func motion() -> String? {
        if let fading = list.fadingRows.values.first { return "\(fading.key) still fades" }
        for case let view as SidebarRowView in list.subviews
            where !view.isHidden && view.alphaValue > 0.01 && list.rowViews[view.key] !== view {
            return "a view of \(view.key) that the list no longer tracks still shows"
        }
        for (key, view) in list.rowViews where view.superview === list && !view.isHidden {
            guard let row = list.displayed.row(for: key) else { continue } // `checkViews` reports a view with no row
            let frame = list.drawnFrame(for: row)
            if !Self.near(view.frame, frame) { return "the view of \(key) is at \(view.frame), its row's frame is \(frame)" }
        }
        return nil
    }

    /// (1) What the list shows equals a full layout of the model's sections now, row for row: the layout a reload
    /// that splices nothing would make, from the list's own sections, metrics and options.
    func checkLayout() -> String? {
        // A change the list holds for the pointer leaves the shown layout behind the model on purpose: there is no
        // layout to compare it with until the release. Its index and its views are still checked.
        guard !list.holdsModelChange else { return nil }
        // Reading the options forgets the revealed members of groups that are no longer folded (`listOptions`): the
        // list's own next reload does that, not this check.
        let revealed = model.revealedMembers
        var options = list.options(includeGap: true)
        model.revealedMembers = revealed
        // The model's caches stay the list's: at the smaller sizes each check makes every row's content again, so it
        // depends on no cache at all; at 15,000 rows it keeps caches of its own across checks.
        options.rowContents = rows <= 2_000 ? RowContentCache() : checkContents
        options.listRules = rows <= 2_000 ? RustReplyCache<ListRule, ListReply>() : checkRules
        let fresh = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: options)
        return difference(list.displayed, fresh, name: "a full layout of the model")
    }

    /// (2) The key index agrees with the rows: every row is found by its key, at its own position. A key listed
    /// twice fails here too (the index holds one position for it).
    func checkIndex() -> String? {
        let shown = list.displayed
        for (index, row) in shown.rows.enumerated() {
            let position = shown.position(of: row.key)
            guard position == index else {
                return "the key index gives \(position.map { "\($0)" } ?? "nil") for \(row.key), whose row is at \(index) of \(shown.rows.count)"
            }
            guard shown.row(for: row.key) == row else { return "row(for: \(row.key)) is not the row at \(index)" }
        }
        return nil
    }

    /// (3) The realized row views, once motion is over: every view stands for a row the layout lists, at that row's
    /// frame (`drawnFrame`: `frame(for:)`, or the stuck place for the one header stuck at the top, itself checked
    /// against the layout), and every row in the visible rect has a view.
    func checkViews() -> String? {
        let shown = list.displayed
        // The header stuck at the top draws at the place the list keeps for it (`stuckHeader`), and `drawnFrame`
        // reads that place: it must be the one this scroll offset and this layout give, or a stale one would pass.
        let stuck = list.findStuckHeader(in: shown)
        if list.stuckHeader != stuck {
            return "the stuck header is \(Self.describe(list.stuckHeader)); this layout at this scroll offset gives \(Self.describe(stuck))"
        }
        for (key, view) in list.rowViews {
            guard let row = shown.row(for: key) else { return "a view is realized for \(key), which the layout does not list" }
            guard view.superview === list, !view.isHidden else { continue }
            let frame = list.drawnFrame(for: row)
            if !Self.near(view.frame, frame) { return "the view of \(key) is at \(view.frame), its row's frame is \(frame)" }
        }
        guard let clip = list.enclosingScrollView?.contentView, clip.bounds.height > 0 else { return nil }
        let visible = clip.bounds
        for index in shown.rowIndices(from: visible.minY, to: visible.maxY) {
            let row = shown.rows[index]
            // More than a point of the row inside the visible rect: a row that only touches its edge may have no view.
            guard row.height > 0, min(row.maxY, visible.maxY) - max(row.y, visible.minY) > 1 else { continue }
            guard let view = list.rowViews[row.key] else {
                return "row \(index) (\(row.key), y \(row.y), height \(row.height)) is in the visible rect \(visible) and has no view"
            }
            if view.isHidden || view.superview !== list { return "the view of visible row \(index) (\(row.key)) is hidden or not in the list" }
        }
        return nil
    }

    // MARK: Every k operations

    /// The heavy check: a fresh model given the same sections and state, in a fresh `SidebarView` and window, scrolled
    /// to the same offset. Its list's layout, its row caches and, for the rows in the visible rect, what each view was
    /// configured with (`configuredContent`: a workspace row's value and content, a header's group, counts and
    /// roll-up), its selection and its frame must be the long-lived list's.
    func checkAgainstFreshList() async -> String? {
        guard !list.holdsModelChange else { return nil }
        heavyChecks += 1
        let copy = SidebarModel(sections: model.sections, activeWorkspaceID: model.activeWorkspaceID)
        copy.selectedItem = model.selectedItem
        copy.selection = model.selection
        copy.revealedMembers = model.revealedMembers
        copy.filterText = model.filterText
        copy.collapsedSections = model.collapsedSections
        copy.collapsedLayoutSections = model.collapsedLayoutSections
        copy.layout = model.layout
        copy.itemInfo = model.itemInfo
        copy.foldsDone = model.foldsDone
        copy.listsArchived = model.listsArchived
        copy.openDoneFolds = model.openDoneFolds
        copy.openShowMore = model.openShowMore
        let settings = DesignSettings()
        settings.sidebarSections = sidebar.design.sidebarSections
        let fresh = SidebarView(model: copy, design: settings)
        fresh.list.pointerIsOverList = { _ in false }
        fresh.list.hoverOccluded = { _ in true }
        let other = Self.show(fresh, x: 340)
        defer { other.close() }
        fresh.renderNow()
        fresh.layoutSubtreeIfNeeded()
        await Self.turn(other)
        fresh.list.reload(animated: false, fromModel: true)
        // The same rows in view: twice, since the fresh window's first turns may still move its own offset.
        for _ in 0..<2 where fresh.list.enclosingScrollView?.contentView.bounds.origin != clipOrigin {
            fresh.list.scrollClip(to: clipOrigin.y, animated: false)
            await Self.turn(other)
        }
        if let failure = difference(list.displayed, fresh.list.displayed, name: "a fresh list's layout") {
            return "heavy check: \(failure)\n    (the list equals a full layout of its own model, so this is state the fresh model was not "
                + "given, or state the long-lived model keeps beyond its sections)"
        }
        let caches = Self.cacheDifference("workspaces", list.workspaces, fresh.list.workspaces)
            ?? Self.cacheDifference("groups", list.groups, fresh.list.groups)
            ?? Self.cacheDifference("groupSubtrees", list.groupSubtrees, fresh.list.groupSubtrees)
            ?? Self.cacheDifference("sections", list.sections, fresh.list.sections)
            ?? Self.cacheDifference("listItems", list.listItems, fresh.list.listItems)
        if let caches { return "heavy check: \(caches)" }
        if list.selectedRowKey != fresh.list.selectedRowKey {
            return "heavy check: the selected row is \(list.selectedRowKey.map { "\($0)" } ?? "none"), a fresh list's "
                + (fresh.list.selectedRowKey.map { "\($0)" } ?? "none")
        }
        return compareVisibleViews(with: fresh.list).map { "heavy check: \($0)" }
    }

    /// The views of the rows in the long-lived list's visible rect against the fresh list's views of the same rows.
    private func compareVisibleViews(with fresh: SidebarListView) -> String? {
        guard let clip = list.enclosingScrollView?.contentView, clip.bounds.height > 0 else { return nil }
        let shown = list.displayed
        let visible = clip.bounds
        for index in shown.rowIndices(from: visible.minY, to: visible.maxY) {
            let row = shown.rows[index]
            guard row.height > 0, min(row.maxY, visible.maxY) - max(row.y, visible.minY) > 1 else { continue }
            guard let mine = list.rowViews[row.key] else { continue } // `checkViews` reports a visible row with no view
            guard let theirs = fresh.rowViews[row.key] else {
                return "a fresh list at the same scroll offset (\(visible.minY)) has no view for visible row \(index) (\(row.key))"
            }
            if type(of: mine) != type(of: theirs) {
                return "the view of \(row.key) is a \(type(of: mine)), a fresh list's a \(type(of: theirs))"
            }
            if mine.configuredContent != theirs.configuredContent {
                let all = Self.fieldDiffs(mine.configuredContent?.base as Any, theirs.configuredContent?.base as Any, path: "configured")
                // A row's content names the motion setting it was configured under (`animatesLoops`): the process's
                // at that time, no part of the model, and this suite turns motion on for one kind of operation.
                let fields = all.filter { !$0.hasPrefix("configured.animatesLoops:") }
                if all.isEmpty || !fields.isEmpty {
                    return "the view of \(row.key) (row \(index)) was configured with other content than a fresh list's view of it "
                        + "(list | fresh): " + (fields.isEmpty ? "unequal in a field this check cannot name" : fields.prefix(6).joined(separator: "; "))
                }
            }
            if mine.isSelected != theirs.isSelected {
                return "the view of \(row.key) is \(mine.isSelected ? "" : "not ")selected, a fresh list's is \(theirs.isSelected ? "" : "not ")selected"
            }
            if !Self.near(mine.frame, theirs.frame) {
                return "the view of \(row.key) is at \(mine.frame), a fresh list's at \(theirs.frame)"
            }
        }
        return nil
    }

    // MARK: Differences, for a failure's message

    /// nil when `shown` equals `fresh`; else the first differing row, field by field with both values, and the
    /// layouts' own fields. `SidebarLayout`'s `==` reads the rows and those fields and never its Rust handle, its
    /// token or its key index, so two layouts of the same rows are equal whichever of them was spliced.
    func difference(_ shown: SidebarLayout, _ fresh: SidebarLayout, name: String) -> String? {
        guard shown != fresh else { return nil }
        var lines: [String] = []
        var rounding = false
        if shown.rows.count != fresh.rows.count { lines.append("rows: shown \(shown.rows.count), \(name) \(fresh.rows.count)") }
        let common = min(shown.rows.count, fresh.rows.count)
        var differing: Int?
        for index in 0..<common where shown.rows[index] != fresh.rows[index] {
            var a = shown.rows[index]
            let b = fresh.rows[index]
            if abs(a.y - b.y) < Self.layoutEpsilon { a.y = b.y }
            if abs(a.height - b.height) < Self.layoutEpsilon { a.height = b.height }
            if a == b {
                rounding = true
                continue
            }
            differing = index
            break
        }
        if let index = differing {
            let before = index > 0 ? "\(shown.rows[index - 1].key)" : "the top"
            lines.append("first differing row \(index) (after \(before)): " + Self.rowDifference(shown.rows[index], fresh.rows[index], name))
        } else if shown.rows.count != fresh.rows.count {
            let extra = shown.rows.count > common ? shown.rows[common] : fresh.rows[common]
            lines.append("the first \(common) rows agree; row \(common) (\(extra.key)) is only in \(shown.rows.count > common ? "the shown layout" : name)")
        }
        func scalar(_ field: String, _ a: CGFloat?, _ b: CGFloat?) {
            guard a != b else { return }
            if let a, let b, abs(a - b) < Self.layoutEpsilon {
                rounding = true
                return
            }
            lines.append("\(field): shown \(a.map { "\($0)" } ?? "nil"), \(name) \(b.map { "\($0)" } ?? "nil")")
        }
        scalar("totalHeight", shown.totalHeight, fresh.totalHeight)
        scalar("gapY", shown.gapY, fresh.gapY)
        scalar("gapHeight", shown.gapHeight, fresh.gapHeight)
        scalar("gapShift", shown.gapShift, fresh.gapShift)
        scalar("rowSpacing", shown.rowSpacing, fresh.rowSpacing)
        scalar("pinnedChatsY", shown.pinnedChatsY, fresh.pinnedChatsY)
        scalar("earlierChatsY", shown.earlierChatsY, fresh.earlierChatsY)
        guard !lines.isEmpty else {
            guard rounding else { return "the list's layout is not \(name), in a field this check does not name" }
            roundingOnly += 1
            return nil
        }
        return "the list's layout is not \(name):\n    " + lines.joined(separator: "\n    ")
            + "\n    shown: \(Self.describe(shown))\n    \(name): \(Self.describe(fresh))"
    }

    static func describe(_ stuck: SidebarStuckHeader?) -> String {
        stuck.map { "\($0.key) at \($0.frame) (its row at y \($0.restY))" } ?? "none"
    }

    /// A layout's own fields, for a failure's message.
    static func describe(_ layout: SidebarLayout) -> String {
        func text(_ value: CGFloat?) -> String { value.map { "\($0)" } ?? "nil" }
        return "rows=\(layout.rows.count) totalHeight=\(layout.totalHeight) gapY=\(text(layout.gapY)) "
            + "pinnedChatsY=\(text(layout.pinnedChatsY)) earlierChatsY=\(text(layout.earlierChatsY))"
    }

    /// Every field of two rows that differs, with both values.
    static func rowDifference(_ a: SidebarRow, _ b: SidebarRow, _ name: String) -> String {
        var fields: [String] = []
        func field<T: Equatable>(_ label: String, _ x: T, _ y: T) {
            if x != y { fields.append("\(label): shown \(clip(String(describing: x))), \(name) \(clip(String(describing: y)))") }
        }
        field("key", a.key, b.key)
        field("y", a.y, b.y)
        field("height", a.height, b.height)
        field("section", a.section, b.section)
        field("group", a.group, b.group)
        field("siblingIndex", a.siblingIndex, b.siblingIndex)
        field("parentIndex", a.parentIndex, b.parentIndex)
        field("isLastInGroup", a.isLastInGroup, b.isLastInGroup)
        field("isCollapsed", a.isCollapsed, b.isCollapsed)
        field("childCount", a.childCount, b.childCount)
        field("groupColor", a.groupColor, b.groupColor)
        field("titlesProjects", a.titlesProjects, b.titlesProjects)
        field("depth", a.depth, b.depth)
        field("standsForGroup", a.standsForGroup, b.standsForGroup)
        if a.content != b.content {
            let inner = fieldDiffs(a.content as Any, b.content as Any, path: "content")
            fields += inner.isEmpty ? ["content: unequal in a field this check cannot name"] : Array(inner.prefix(8))
        }
        return fields.isEmpty ? "unequal in a field this check does not name" : fields.joined(separator: "; ")
    }

    /// The first key at which two of the list's row caches differ, with the fields that differ there.
    static func cacheDifference<Key: Hashable, Value: Equatable>(_ name: String, _ kept: [Key: Value], _ fresh: [Key: Value]) -> String? {
        guard kept != fresh else { return nil }
        let keys = Set(kept.keys).union(fresh.keys).sorted { "\($0)" < "\($1)" }
        guard let key = keys.first(where: { kept[$0] != fresh[$0] }) else { return nil }
        let fields = fieldDiffs(kept[key] as Any, fresh[key] as Any, path: "\(key)")
        return "the list's \(name) cache (\(kept.count) entries) is not a fresh list's (\(fresh.count)); first at \(key) (list | fresh): "
            + (fields.isEmpty ? "unequal in a field this check cannot name" : fields.prefix(6).joined(separator: "; "))
    }

    /// The stored fields in which `a` and `b` read differently, by path. It reads through structs, classes (a row
    /// keeps its fields in one shared box), enum payloads, optionals and arrays down to values that print themselves.
    static func fieldDiffs(_ a: Any, _ b: Any, path: String, depth: Int = 0) -> [String] {
        // Equal values differ in no field, however they print (a set's or a dictionary's order is its own).
        if let left = a as? AnyHashable, let right = b as? AnyHashable, left == right { return [] }
        let (x, y) = (Mirror(reflecting: a), Mirror(reflecting: b))
        let style = x.displayStyle
        let nests = style == .struct || style == .class || style == .tuple || style == .enum || style == .collection || style == .optional
        guard nests, style == y.displayStyle, depth < 14, !x.children.isEmpty, x.children.count == y.children.count else {
            let (left, right) = (clip(String(describing: a)), clip(String(describing: b)))
            return left == right ? [] : ["\(path): \(left) | \(right)"]
        }
        return zip(x.children, y.children).enumerated().flatMap { index, pair in
            fieldDiffs(pair.0.value, pair.1.value, path: "\(path).\(pair.0.label ?? "\(index)")", depth: depth + 1)
        }
    }
}
