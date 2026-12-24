#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileModel
import UIKit

/// When the Metal list animates a change, by the UICollectionView list's rules (`WorkspacesListController.applyPending`):
/// - never under a moving list (a finger on it, or its coast): the change shows at once;
/// - a live reorder while the list moves waits for it to rest, the rows' contents changing in place meanwhile, and
///   animates then only at the top;
/// - at rest at the top, a reorder animates (a row moving to the top slides there);
/// - a change of the rows above the one being read shows at once (nothing of it is on screen to animate);
/// - with `devswitch.workspaces.fastScrollHold` on, a change of the list's structure waits for a fast list to slow, at
///   most `ListMotion.longestHold`.
struct WorkspacesMetalMotionRules {
    /// The order a scroll holds back (the list still shows `shownSections`).
    var deferredSections: [ListSectionIDs]?
    var restTimer: Timer?
    var slowTimer: Timer?
    var heldForFastSince: TimeInterval?
    var lastStep: (y: CGFloat, at: TimeInterval)?
    /// Counted for tests and the bench, as the UIKit list counts them.
    var unanimatedWhileScrolling = 0
    var unanimatedAboveReader = 0
    var deferredReorders = 0
    var restedApplies = 0
    var fastScrollHolds = 0
    /// Changes shown at once that moved the offset to keep the row being read in place (`restore`).
    var keptReader = 0
}

extension WorkspacesMetalController {
    /// A finger moves the list: on it, or its coast (UIKit's flags).
    func isScrolling() -> Bool {
        guard let scroll = list?.scrollView else { return false }
        return fingerMoves(scroll)
    }

    /// At the top of the list (nothing scrolled under the bars) and on screen.
    func isAtRestAtTop() -> Bool {
        guard let list, list.window != nil, !isScrolling() else { return false }
        return list.engine.offset <= 0.5
    }

    /// Whether every section shows the same rows, in any order (a pure reorder).
    static func sameRows(_ a: [ListSectionIDs], _ b: [ListSectionIDs]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            guard x.id == y.id, x.items.count == y.items.count, Set(x.items) == Set(y.items) else { return false }
        }
        return true
    }

    /// Whether `sections` differ from the ones shown in what comes before the row being read (the first row at least
    /// half below the bars). False at the top, where nothing is above.
    func rowsAboveReaderChange(to sections: [ListSectionIDs]) -> Bool {
        guard let list, list.window != nil, !shownSections.isEmpty, list.engine.offset > 0.5 else { return false }
        let clearTop = CGFloat(list.engine.contentInsetTop)
        guard let reader = list.engine.lastFrame.rows.first(where: { $0.index != nil && $0.frame.midY >= clearTop })?.id
        else { return true }
        func above(_ sections: [ListSectionIDs]) -> [String]? {
            var found: [String] = []
            for section in sections {
                found.append("\u{1F}" + section.id)
                for item in section.items {
                    if item == reader { return found }
                    found.append(item)
                }
            }
            return nil
        }
        guard let before = above(shownSections), let after = above(sections) else { return true }
        return before != after
    }

    // MARK: The row being read, kept in place

    /// The rows on screen a change shown at once keeps in place, best first, each with its top in the viewport: the
    /// rows whose middle is below the bars, top first, then the ones the bars cut (`WorkspacesListController
    /// .readingAnchor`). Empty at the list's top, where the list stays at its top.
    func readingAnchor() -> [(id: String, y: CGFloat)] {
        guard let list, list.window != nil, !shownSections.isEmpty, list.engine.offset > 0.5 else { return [] }
        let engine = list.engine
        let clearTop = CGFloat(engine.contentInsetTop)
        var reading: [(id: String, y: CGFloat)] = []
        var peeking: [(id: String, y: CGFloat)] = []
        for index in engine.indices(above: 0, below: 0) {
            guard let slot = engine.slotFrame(index), slot.maxY > clearTop, slot.minY < list.bounds.height else { continue }
            let id = engine.items[index].row.id
            if slot.midY > clearTop { reading.append((id, slot.minY)) } else { peeking.append((id, slot.minY)) }
        }
        return reading + peeking
    }

    /// The first row of `anchor` still listed and not in `moved` back where it was on screen, within the scroll range
    /// (`WorkspacesListController.restore`).
    func restore(_ anchor: [(id: String, y: CGFloat)], excluding moved: Set<String>) {
        guard let list, let kept = anchor.first(where: { !moved.contains($0.id) && list.engine.index(of: $0.id) != nil }),
              let index = list.engine.index(of: kept.id), let slot = list.engine.slotFrame(index) else { return }
        let shift = slot.minY - kept.y
        guard abs(shift) > 0.5 else { return }
        let scroll = list.scrollView
        let minY = -scroll.adjustedContentInset.top
        let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        // The scroll view tells the engine (`scrollViewDidScroll`).
        scroll.contentOffset.y = min(max(scroll.contentOffset.y + shift, minY), maxY)
        rules.keptReader += 1
    }

    // MARK: A reorder held for rest

    func watchForRest() {
        guard rules.restTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyDeferredOrder() }
        }
        RunLoop.main.add(timer, forMode: .common)
        rules.restTimer = timer
    }

    /// The order a scroll held, once the list rests: animated at the top only.
    func applyDeferredOrder() {
        guard let target = rules.deferredSections else {
            rules.restTimer?.invalidate()
            rules.restTimer = nil
            return
        }
        guard !isScrolling() else { return }
        rules.deferredSections = nil
        rules.restTimer?.invalidate()
        rules.restTimer = nil
        guard target != shownSections else { return }
        let animated = isAtRestAtTop() && !UIAccessibility.isReduceMotionEnabled
        rules.restedApplies += 1
        shownSections = target
        show(animated: animated)
    }

    // MARK: A fast scroll (behind its switch, off by default)

    /// The list stepped: at `ListMotion.fastSpeed` or more, the owner's motion hears it (`offsetChanged`).
    func noteScrollStep() {
        guard let scroll = list?.scrollView else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let y = scroll.contentOffset.y
        defer { rules.lastStep = (y, now) }
        guard let last = rules.lastStep, now > last.at else { return }
        let speed = abs(y - last.y) / (now - last.at)
        if speed >= CmuxMobileModel.ListMotion.fastSpeed { actions?.motion?.movedFast(now: now) }
    }

    /// Whether a model that changes the list's structure waits for a fast list to slow.
    func holdsForFastScroll(_ next: WorkspacesListModel) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let motion = actions?.motion, pendingItems == nil, !shownSections.isEmpty, list?.window != nil,
              motion.isFast(now: now) else {
            rules.heldForFastSince = nil
            return false
        }
        guard let since = rules.heldForFastSince else {
            rules.heldForFastSince = now
            rules.fastScrollHolds += 1
            return true
        }
        if now - since < CmuxMobileModel.ListMotion.longestHold { return true }
        rules.heldForFastSince = nil
        return false
    }

    func watchForSlow() {
        guard rules.slowTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.pending == nil {
                    self.stopWatchingForSlow()
                } else if !self.applyScheduled {
                    self.applyPending()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rules.slowTimer = timer
    }

    func stopWatchingForSlow() {
        rules.slowTimer?.invalidate()
        rules.slowTimer = nil
    }
}
#endif
