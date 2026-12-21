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
        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        subject.hostView.layoutSubtreeIfNeeded()
        metal.flush()
        _ = subject.pose("groups")
        let stuckBefore = list.stuckHeader?.key
        _ = subject.pose("collapsed")
        subject.hostView.layoutSubtreeIfNeeded()
        metal.flush()
        report("now", list, metal, stuckBefore: stuckBefore)
        #expect(drawnTwice(list, metal).isEmpty, "rows drawn by their view and the Metal list at once")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        metal.flush()
        report("settled", list, metal, stuckBefore: stuckBefore)
        #expect(drawnTwice(list, metal).isEmpty, "rows drawn by their view and the Metal list at once, settled")
    }

    /// The rows whose own view shows in the window while the Metal list draws them too.
    func drawnTwice(_ list: SidebarListView, _ metal: SidebarMetalList) -> [SidebarRowKey] {
        shownRowViews(list).compactMap { view in
            guard list.displayed.row(for: view.key) != nil, !metal.hides(view.key, in: list) else { return nil }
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
            "\(view.key)@\(Int(view.frame.minY)) super=\(view.superview.map { "\(type(of: $0))" } ?? "-") metalHides=\(metal.hides(view.key, in: list))"
        }
        let groupViews = list.rowViews.filter { if case .group = $0.key { true } else { false } }.map { key, view in
            "\(key) hidden=\(view.isHidden)/\(view.layer?.isHidden ?? false) alpha=\(view.alphaValue) super=\(view.superview.map { "\(type(of: $0))" } ?? "-") pill=\(String(describing: (view as? GroupHeaderRowView)?.pill.backgroundColor))"
        }
        print("METALSTUCKFOLD \(moment) stuckBefore=\(String(describing: stuckBefore)) stuck=\(String(describing: list.stuckHeader?.key)) hovered=\(String(describing: list.hoveredKey)) selected=\(String(describing: list.selectedRowKey)) veil=\(!list.stuckVeil.isHidden) shown=\(shown) groups=\(groupViews) twice=\(drawnTwice(list, metal))")
    }
}
