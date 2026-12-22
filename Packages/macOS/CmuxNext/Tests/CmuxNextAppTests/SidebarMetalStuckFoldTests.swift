import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// A row draws once while the Metal list draws: either its own view shows it (the stuck header, a block, a lifted
/// row) or the Metal list does, never both. The bench's `collapsed` still folds the top group, whose header was the
/// stuck one at the top: in dark its translucent glass bar came out twice as strong.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalStuckFoldTests {
    @Test(arguments: ["dark", "light"]) func aFoldedStuckHeaderDrawsOnce(_ look: String) throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            NSApp.appearance = nil
        }
        ListBenchAppearance.begin(look)
        _ = ListBenchAppearance.settle(look, view: subject.hostView)
        let list = subject.list
        try Self.settleHost(subject)
        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        try Self.settleHost(subject)
        metal.flush()
        _ = subject.pose("groups")
        // The pose the bench's stills take before `collapsed`: the top group open at the top, its header stuck.
        _ = subject.pose("pins")
        let stuckBefore = list.stuckHeader?.key
        _ = subject.pose("collapsed")
        try Self.settleHost(subject)
        metal.flush()
        report("now", list, metal, stuckBefore: stuckBefore)
        #expect(drawnTwice(list, metal).isEmpty, "rows drawn by their view and the Metal list at once")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        metal.flush()
        report("settled", list, metal, stuckBefore: stuckBefore)
        #expect(drawnTwice(list, metal).isEmpty, "rows drawn by their view and the Metal list at once, settled")
    }

    /// The bench's stills in their order: the light pass's `selection` pose leaves a workspace of the top group selected,
    /// and the dark pass's `collapsed` pose folds that group, so its header holds the selection and the list keeps its
    /// view. In dark its translucent glass bar came out twice as strong (Metal (63,124,181) against (52,92,129)); in
    /// light the bar is almost opaque. Fails when a row's view shows while the Metal list draws it, or when the Metal
    /// frame places the header more than once.
    @Test(arguments: ["dark", "light"]) func aFoldedHeaderHoldingTheSelectionDrawsOnce(_ look: String) throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            NSApp.appearance = nil
        }
        ListBenchAppearance.begin(look)
        _ = ListBenchAppearance.settle(look, view: subject.hostView)
        let list = subject.list
        try Self.settleHost(subject)
        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        try Self.settleHost(subject)
        metal.flush()
        _ = subject.pose("selection")
        for pose in ["groups", "pins", "collapsed"] { _ = subject.pose(pose) }
        try Self.settleHost(subject)
        for moment in ["now", "settled"] {
            if moment == "settled" { RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5)) }
            metal.flush()
            _ = metal.view.surface.renderImage()
            report("selected-fold-\(moment)", list, metal, stuckBefore: nil)
            let top = try #require(list.displayed.rows.first { if case .group = $0.key { true } else { false } }, "no group")
            let id = SidebarMetalRow.id(top.key)
            let placed = metal.view.engine.lastFrame.rows.filter { $0.id == id }
            let content = metal.view.engine.item(id).map { String(describing: $0.row.content) } ?? "-"
            print("METALSELFOLD \(moment) top=\(top.key) selected=\(String(describing: list.selectedRowKey)) "
                  + "collapsed=\(top.isCollapsed) placed=\(placed.count) hides=\(metal.leavesSlot(top.key, in: list)) "
                  + "view=\(list.rowViews[top.key].map { "hidden=\($0.isHidden)/\($0.layer?.isHidden ?? false) super=\($0.superview.map { "\(type(of: $0))" } ?? "-")" } ?? "none") "
                  + "content=\(content)")
            #expect(drawnTwice(list, metal).isEmpty, "rows drawn by their view and the Metal list at once (\(moment))")
            #expect(placed.count <= 1, "the Metal frame places \(top.key) \(placed.count) times (\(moment))")
        }
    }

    /// Lays the bench window out the way its first display would: the sidebar's height comes from constraints on the
    /// window's content, which a layout of the sidebar's own subtree does not resolve (its clip stayed 0 pt tall on
    /// the fleet's test hosts). Fails, with the frames up to the window, when the clip still has no height.
    static func settleHost(_ subject: SidebarListBenchSubject) throws {
        let window = try #require(subject.hostView.window, "the bench window was not made")
        // A test host with no screen left the bench window 1 pt tall: the window takes its content's fitting height,
        // and nothing pins the sidebar's. Pin the content to the bench's size, as a screen's frame does.
        if let content = window.contentView, window.contentLayoutRect.size != SidebarListBenchHost.windowSize {
            NSLayoutConstraint.activate([
                content.widthAnchor.constraint(equalToConstant: SidebarListBenchHost.windowSize.width),
                content.heightAnchor.constraint(equalToConstant: SidebarListBenchHost.windowSize.height),
            ])
            window.setContentSize(SidebarListBenchHost.windowSize)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        window.displayIfNeeded()
        // One turn of the run loop: AppKit's deferred layout and display pass for the window.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        subject.list.layoutSubtreeIfNeeded()
        let clip = subject.list.enclosingScrollView?.contentView.frame ?? .zero
        if clip.height <= 0 {
            var chain: [String] = []
            var view: NSView? = subject.list
            while let next = view {
                chain.append("\(type(of: next)) \(next.frame)")
                view = next.superview
            }
            print("METALHOST window=\(window.frame) visible=\(window.isVisible) screen=\(window.screen != nil) chain=\(chain)")
        }
        try #require(clip.height > 0, "the bench window's list has no height")
    }

    /// The rows whose own view shows in the window while the Metal list draws them too.
    func drawnTwice(_ list: SidebarListView, _ metal: SidebarMetalList) -> [SidebarRowKey] {
        shownRowViews(list).compactMap { view in
            // A live row (the hover, a spinner) is drawn by its own view alone: its Metal slot draws only its lines.
            guard list.displayed.row(for: view.key) != nil, !metal.leavesSlot(view.key, in: list),
                  !metal.liveRows.contains(view.key) else { return nil }
            return view.key
        }
    }

    func shownRowViews(_ list: SidebarListView) -> [SidebarRowView] {
        var found: [SidebarRowView] = []
        var pending: [NSView] = list.subviews
        while let next = pending.popLast() {
            if next === list.metal?.shelf { continue }
            if let row = next as? SidebarRowView {
                if !row.isHiddenOrHasHiddenAncestor, row.layer?.isHidden != true, row.alphaValue > 0, row.window != nil { found.append(row) }
                continue
            }
            pending.append(contentsOf: next.subviews)
        }
        return found
    }

    func report(_ moment: String, _ list: SidebarListView, _ metal: SidebarMetalList, stuckBefore: SidebarRowKey?) {
        let shown = shownRowViews(list).map { view in
            "\(view.key)@\(Int(view.frame.minY)) super=\(view.superview.map { "\(type(of: $0))" } ?? "-") metalHides=\(metal.leavesSlot(view.key, in: list))"
        }
        let groupViews = list.rowViews.filter { if case .group = $0.key { true } else { false } }.map { key, view in
            "\(key) hidden=\(view.isHidden)/\(view.layer?.isHidden ?? false) alpha=\(view.alphaValue) super=\(view.superview.map { "\(type(of: $0))" } ?? "-") pill=\(String(describing: (view as? GroupHeaderRowView)?.pill.backgroundColor))"
        }
        print("METALSTUCKFOLD \(moment) stuckBefore=\(String(describing: stuckBefore)) stuck=\(String(describing: list.stuckHeader?.key)) hovered=\(String(describing: list.hoveredKey)) selected=\(String(describing: list.selectedRowKey)) veil=\(!list.stuckVeil.isHidden) shown=\(shown) groups=\(groupViews) twice=\(drawnTwice(list, metal))")
    }
}
