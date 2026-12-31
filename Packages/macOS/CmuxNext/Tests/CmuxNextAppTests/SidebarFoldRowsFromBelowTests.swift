import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Reported 2026-12-08, on folding an open group in a list longer than its window: the rows under the group slide up
/// as one block, and the rows that end up under that block were drawn at their final places from the first refresh,
/// fading in, so the block's last rows passed over them: two rows' text over each other for the first refreshes of
/// every such fold. The bar: no frame with two rows' text over each other; the rows under the group come up with the
/// fold, in one motion.
///
/// The fold read the rows before it from the ones already drawn plus the group's own, so a row a collapse brings into
/// view was not among them and was taken for a newly opened row. A collapse opens no row: every row under the group
/// starts the fold where it was (the folded height lower), whole and opaque, and rises on the rows' spring behind the
/// rows above it, whatever `ui.animations.newWorkspace` says of rows that are new.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarFoldRowsFromBelowTests {
    static let work = GroupID("g-work")

    static func ws(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }

    /// A loose row (the active one, so the list stays at its top), group Work (open, `members` rows), then six loose
    /// rows, a folded group and thirty more loose rows. With 8 members some rows under Work are drawn before the fold
    /// and more come into view behind them; with 40 Work is taller than the list and its overscan, so none is drawn.
    static func sections(members: Int) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let rows = (1...members).map { ws("m\($0)") }
        let later = SidebarGroup(id: GroupID("g-later"), name: "Later", color: .green, isCollapsed: true, workspaces: [ws("l1"), ws("l2")])
        var nodes: [SidebarNode] = [.workspace(ws("a1")), .group(SidebarGroup(id: work, name: "Work", color: .blue, workspaces: rows))]
        nodes += (1...6).map { SidebarNode.workspace(ws("b\($0)")) }
        nodes.append(.group(later))
        nodes += (1...30).map { SidebarNode.workspace(ws("c\($0)")) }
        return [SidebarSection(kind: .machine(machine), nodes: nodes)]
    }

    /// `sections(members:)` in a window on screen, the list at its top, Reduce Motion off, and new workspace rows opening
    /// with motion or not (`ui.animations.newWorkspace`, off by default). The closure puts the settings back and closes
    /// the window.
    static func sidebar(members: Int, newWorkspaceMotion: Bool) throws -> (SidebarModel, SidebarListView, restore: () -> Void) {
        _ = NSApplication.shared
        let model = SidebarModel(sections: sections(members: members), activeWorkspaceID: WorkspaceID("a1"))
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 480)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 480), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(sidebar)
        window.orderFrontRegardless()
        if window.screen == nil { window.close() } // the require below throws before the test's restore
        try #require(window.screen != nil)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        let kinds = DesignSettings.shared.enabledAnimations
        if newWorkspaceMotion {
            DesignSettings.shared.enabledAnimations.insert(.newWorkspace)
        } else {
            DesignSettings.shared.enabledAnimations.remove(.newWorkspace)
        }
        Motion.reduceMotionOverride = false
        return (model, sidebar.list, {
            Motion.reduceMotionOverride = nil
            DesignSettings.shared.enabledAnimations = kinds
            window.close()
        })
    }

    /// The render server's additive springs on `view`'s layer (`SidebarDragSpring`), each with the media time it begins at.
    static func springs(_ view: NSView) -> [(spring: CASpringAnimation, begin: CFTimeInterval)] {
        var found: [(spring: CASpringAnimation, begin: CFTimeInterval)] = []
        guard let layer = view.layer else { return found }
        for key in layer.animationKeys() ?? [] {
            guard let spring = layer.animation(forKey: key) as? CASpringAnimation, spring.isAdditive else { continue }
            found.append((spring: spring, begin: layer.convertTime(spring.beginTime, to: nil)))
        }
        return found
    }

    /// Where `view` is drawn at media time `time`, in the list's coordinates (y down): its model geometry plus what the
    /// additive springs on its layer still carry then (`MotionPath.springProgress`, Core Animation's spring). `runsUp`:
    /// the list's layer space runs up, so a layer's y is counted from the list's bottom.
    static func drawn(_ view: NSView, at time: CFTimeInterval, in list: NSView, runsUp: Bool) -> NSRect {
        guard let layer = view.layer else { return view.frame }
        var y = layer.position.y, height = layer.bounds.height
        for (spring, begin) in springs(view) {
            guard let from = spring.fromValue as? NSValue else { continue }
            let left = 1 - MotionPath.springProgress(spring, at: time - begin)
            if spring.keyPath == "position" {
                y += from.pointValue.y * left
            } else if spring.keyPath == "bounds.size" {
                height += from.sizeValue.height * left
            }
        }
        let minY = y - layer.anchorPoint.y * height
        let top = runsUp ? (list.layer?.bounds.height ?? 0) - minY - height : minY
        return NSRect(x: view.frame.minX, y: top, width: view.frame.width, height: height)
    }

    @Test(.enabled("needs an awake display and animations on, or every fold snaps anyway") {
        await SidebarInsertWhileDisplayAsleepTests.animatesHere()
    }, arguments: [8, 40], [true, false])
    func theRowsUnderACollapsedGroupComeUpWithTheFold(members: Int, newWorkspaceMotion: Bool) throws {
        let (model, list, restore) = try Self.sidebar(members: members, newWorkspaceMotion: newWorkspaceMotion)
        defer { restore() }
        // Where each row under the group is before the fold, and which rows are drawn.
        let headerY = try #require(list.displayed.row(for: .group(Self.work))).y
        var before: [SidebarRowKey: NSRect] = [:]
        for row in list.displayed.rows where row.y > headerY && row.group != Self.work { before[row.key] = list.frame(for: row) }
        let hadViews = Set(list.rowViews.keys)

        model.noteUserIntent()
        model.setGroupCollapsed(Self.work, true)

        let header = try #require(list.rowViews[.group(Self.work)], "the folded group's header has no view")
        let under = list.rowViews.filter { before[$0.key] != nil }.sorted { $0.value.frame.minY < $1.value.frame.minY }
        let block = under.filter { hadViews.contains($0.key) }
        let fromBelow = under.filter { !hadViews.contains($0.key) }
        try #require(!fromBelow.isEmpty, "the fold brought no row into view from under the group")
        let first = try #require(under.first)
        let closed = try #require(before[first.key]).minY - first.value.frame.minY
        try #require(closed > header.frame.height, "the fold closed \(closed) pt")
        let runsUp = abs((header.layer?.frame.minY ?? header.frame.minY) - header.frame.minY) > 0.5

        // The fold's spring: every row it moves begins at one instant (`SidebarDragSpring.move`).
        let moving = under.flatMap { Self.springs($0.value) }
        let (spring, begin) = try #require(moving.first, "the fold showed in one step: no row under the group moves on the spring")

        // Each row under the group starts the fold where it was, whole and opaque.
        var misplaced: [String] = []
        for (key, view) in under {
            let was = try #require(before[key])
            let start = Self.drawn(view, at: begin, in: list, runsUp: runsUp)
            let fade = (view.layer?.animation(forKey: "opacity") as? CABasicAnimation)?.fromValue as? NSNumber
            let fadesIn = (fade?.floatValue ?? 1) < 1 || view.alphaValue != 1
            if abs(start.minY - was.minY) > 0.5 || abs(start.height - was.height) > 0.5 || fadesIn {
                misplaced.append("\(key) starts at y \(start.minY), \(start.height) pt tall\(fadesIn ? ", fading in" : "");"
                    + " it was at y \(was.minY), \(was.height) pt tall")
            }
        }

        // Refresh by refresh: the rows from below drawn above the edge the fold has reached, where other rows' text still
        // shows: the bottom of the group's closing slot, and of the rows under the group that were drawn before it.
        var doubled: [Int] = []
        for refresh in 0...12 {
            let time = begin + Double(refresh) / 60
            var edge = header.frame.maxY + closed * (1 - MotionPath.springProgress(spring, at: time - begin))
            for (_, view) in block { edge = max(edge, Self.drawn(view, at: time, in: list, runsUp: runsUp).maxY) }
            doubled.append(fromBelow.filter { Self.drawn($0.value, at: time, in: list, runsUp: runsUp).minY < edge - 0.5 }.count)
        }
        print("FOLD-ROWS-FROM-BELOW members=\(members) newWorkspaceMotion=\(newWorkspaceMotion) drawnBefore=\(block.count)"
            + " fromBelow=\(fromBelow.count) closed=\(closed) misplaced=\(misplaced.count) doubled=\(doubled)")
        #expect(misplaced.isEmpty,
                "\(misplaced.count) of \(under.count) rows under the group do not start the fold where they were: \(misplaced.prefix(3))")
        #expect(doubled.allSatisfy { $0 == 0 }, "rows from below drawn over other rows' text, per refresh: \(doubled)")
    }
}
