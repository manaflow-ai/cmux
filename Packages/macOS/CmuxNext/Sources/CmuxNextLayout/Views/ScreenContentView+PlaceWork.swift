import AppKit

/// A layout change is on screen from the pass that shows it. A change that waits for its frame tick
/// (`ScreenContentView+SnapFrame`) keeps the layout before it on screen, whole, for the ticks it waits: a pane it
/// brings in is not placed yet, and a pane it takes out still shows as it was.
///
/// A tab can change panes with such a change: dropped on a pane's edge it goes to the pane that drop makes, and a
/// pane's only tab dropped into another pane leaves a pane that closes. A tab has one view, and one view is in one
/// place. Taken at the drop, it left its old pane while that pane was still on screen: the pane stood without it for
/// those ticks, empty when it was its only tab. Taken after the pass, a new pane showed a frame without it.
///
/// So the content keeps work for that pass (``LayoutRootView/beforePlacing(_:_:_:)``): the take of the view by the
/// pane that shows it next, and the old pane's own change to what it shows next. The pass runs every take, then every
/// swap, as its first step: before it hides what the change took out and before it places any pane, in one transaction
/// with actions off. The frame before the pass shows the old layout with the tab where it was, and the pass's frame
/// shows the new layout with the tab in its new pane.
///
/// Nothing here waits on its own: no timer, and no state that outlives the pass. The pass is the one the change
/// already has (its own turn, the frame's one presentation, or the tick a held change shows at, which
/// `ScreenContentView.commitBound` bounds), so its bound is this work's bound.
public enum PlaceStep: Sendable {
    /// A pane takes what it shows next from the pane that shows it now.
    case take
    /// The pane it was taken from shows what it shows next, or nothing more when it leaves.
    case swap
}

/// The work kept for the pass that shows a screen's layout change, by step, in the order it was kept.
struct PlaceWork {
    private(set) var takes: [(pane: PaneID, work: @MainActor () -> Void)] = []
    private(set) var swaps: [(pane: PaneID, work: @MainActor () -> Void)] = []

    var isEmpty: Bool { takes.isEmpty && swaps.isEmpty }

    /// Keeps `work` for `pane`'s `step`. A second work for the same pane and step replaces the first, at its place.
    /// O(the works kept for that step).
    mutating func keep(_ work: @escaping @MainActor () -> Void, for pane: PaneID, _ step: PlaceStep) {
        func put(into list: inout [(pane: PaneID, work: @MainActor () -> Void)]) {
            if let index = list.firstIndex(where: { $0.pane == pane }) { list[index].work = work } else { list.append((pane, work)) }
        }
        switch step {
        case .take: put(into: &takes)
        case .swap: put(into: &swaps)
        }
    }
}

extension ScreenContentView {
    /// Whether `pane` came into this screen with a layout change whose pass has not begun.
    func awaitsFirstPlace(_ pane: PaneID) -> Bool { frameInput.unplaced.contains(pane) }

    /// Whether a layout change whose pass has not begun took `pane` out of this screen: it still shows as it was.
    func leavesAtItsPass(_ pane: PaneID) -> Bool { frameInput.leaving.contains(pane) }

    /// Keeps `work` for the pass that first places `pane` or that hides it. False, keeping nothing, when `pane` waits
    /// for neither.
    func beforePlacing(_ pane: PaneID, _ step: PlaceStep, _ work: @escaping @MainActor () -> Void) -> Bool {
        guard frameInput.unplaced.contains(pane) || frameInput.leaving.contains(pane) else { return false }
        frameInput.placeWork.keep(work, for: pane, step)
        return true
    }

    /// The pass that shows a layout change begins, or this screen goes: no pane waits for its first place or to be
    /// hidden any more, and the work kept for that pass runs, every take and then every swap. The panes stop waiting
    /// and the work is taken before any of it runs, so a work that asks ``awaitsFirstPlace(_:)`` or
    /// ``leavesAtItsPass(_:)`` hears no, and one that keeps more work or changes the layout leaves that to the next
    /// pass. A pane that left before its first pass, or came back before the pass that would hide it, keeps its work
    /// until here too: what waited on it is not left waiting. O(1) with nothing kept, which is every pass but one that
    /// brings a pane in or takes one out.
    func runPlaceWork() {
        guard !frameInput.unplaced.isEmpty || !frameInput.leaving.isEmpty || !frameInput.placeWork.isEmpty else { return }
        let work = frameInput.placeWork
        (frameInput.unplaced, frameInput.leaving, frameInput.placeWork) = ([], [], PlaceWork())
        guard !work.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in work.takes { item.work() }
        for item in work.swaps { item.work() }
        CATransaction.commit()
    }
}

extension LayoutRootView {
    /// Whether `pane` is new in the layout and no pass has placed it yet: true from the layout update that brings it
    /// in (from before its content is made) until the pass that shows that update begins. What it shows first can
    /// wait for that pass (``beforePlacing(_:_:_:)``). O(the screens).
    public func awaitsFirstPlace(_ pane: PaneID) -> Bool {
        screenViews.values.contains { $0.awaitsFirstPlace(pane) }
    }

    /// Whether a layout update took `pane` out and no pass has hidden it yet: it still shows as it was, until the pass
    /// that shows that update begins. What it shows can stay until that pass (``beforePlacing(_:_:_:)``). O(the screens).
    public func leavesAtItsPass(_ pane: PaneID) -> Bool {
        screenViews.values.contains { $0.leavesAtItsPass(pane) }
    }

    /// Keeps `work` for the pass that first places `pane` (``awaitsFirstPlace(_:)``) or that hides it
    /// (``leavesAtItsPass(_:)``), which runs it before it hides what the change took out and before it places any
    /// pane: every ``PlaceStep/take``, then every ``PlaceStep/swap``, with actions off. One work per pane and step: a
    /// second replaces the first. False, keeping nothing, when `pane` waits for no such pass: the caller does its work
    /// as it would without this. A pane that leaves the layout before the pass that would place it, or comes back
    /// before the one that would hide it, has its work run in its screen's next pass, or when the screen goes.
    /// O(the screens).
    @discardableResult
    public func beforePlacing(_ pane: PaneID, _ step: PlaceStep, _ work: @escaping @MainActor () -> Void) -> Bool {
        for screen in screenViews.values where screen.beforePlacing(pane, step, work) { return true }
        return false
    }
}
