#if os(iOS)
import CmuxMobileModel
import OSLog
import QuartzCore
import UIKit

private let dragLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-drag")

/// A Workspaces list that holds its models around a drag and a drop (`WorkspacesCollection+Drag.swift`, the rules):
/// the UICollectionView list (`WorkspacesListController`) and the Metal one (`WorkspacesMetalController`) share
/// these, so a drop settles the same in both and `WorkspacesDragSettleTests` runs against each.
@MainActor
protocol WorkspacesRowDropHolding: AnyObject, Sendable {
    var pending: WorkspacesListModel? { get set }
    var pendingAnimated: Bool { get set }
    var lastModel: WorkspacesListModel? { get set }
    var rowDrag: RowDrag? { get set }
    var dropSettle: DropSettle? { get set }
    var dropSettleTimer: Timer? { get set }
    func applyPending()
    func forgetShownModel()
}

extension WorkspacesRowDropHolding {
    // MARK: Holding models

    /// Whether the model waiting must wait more: a drag is on, or the list shows a drop no model
    /// shows yet. Releasing it animates the change.
    func holdsForRowDrag() -> Bool {
        if let drag = rowDrag, drag.began || drag.dropped { return true }
        guard let settle = dropSettle else { return false }
        let now = CACurrentMediaTime()
        let shows = pending.map { Self.shows(settle, in: $0.sections) } ?? true
        let waiting = !settle.refused && now < settle.deadline
        if waiting, !shows {
            scheduleSettleCheck(at: settle.deadline)
            return true
        }
        // Shown where it was dropped, and the Mac has not answered yet: this model shows, and the
        // wait goes on (a later model without the drop is held until the answer).
        if waiting, !settle.answered { return false }
        // Answered and shown, refused, or past the limit: the model as it is. A model that still
        // differs (the Mac's own place for it, or the place before a refusal) slides there.
        if !shows {
            pendingAnimated = true
            dragLog.debug("drop settled elsewhere: \(settle.id, privacy: .public) refused=\(settle.refused)")
        }
        endSettle()
        return false
    }

    func endSettle() {
        dropSettle = nil
        dropSettleTimer?.invalidate()
        dropSettleTimer = nil
    }

    /// Whether `sections` show the row where the list showed it dropped.
    static func shows(_ settle: DropSettle, in sections: [ListSectionIDs]) -> Bool {
        for section in sections {
            guard let at = section.items.firstIndex(of: settle.id) else { continue }
            if settle.hidden { return false }
            let above = at > 0 ? section.items[at - 1] : nil
            let below = at + 1 < section.items.count ? section.items[at + 1] : nil
            return above == settle.above || below == settle.below
        }
        return settle.hidden
    }

    func scheduleSettleCheck(at deadline: CFTimeInterval) {
        if let timer = dropSettleTimer {
            // A deadline moved earlier (an accepted answer) gets its own check.
            guard timer.fireDate.timeIntervalSinceNow > deadline - CACurrentMediaTime() + 0.01 else { return }
            timer.invalidate()
            dropSettleTimer = nil
        }
        let delay = max(0.05, deadline - CACurrentMediaTime())
        dropSettleTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dropSettleTimer = nil
                self.releaseHeldModel()
            }
        }
    }

    /// Applies the model held for a drag or a drop, if any.
    func releaseHeldModel() {
        guard pending != nil else { return }
        applyPending()
    }

    /// The owner's answer for a drop. Taken: the Mac's document read after it is the model now (or
    /// the next one). Refused, not sent or nothing to move: the model it has shows at once, animated;
    /// with no model waiting, the last one handed over (the list moved the row itself).
    func dropAnswered(id: String, accepted: Bool) {
        guard var settle = dropSettle, settle.id == id else { return }
        if accepted {
            settle.answered = true
            settle.deadline = min(settle.deadline, CACurrentMediaTime() + 0.6)
            dropSettle = settle
            if pending == nil {
                // The list shows the drop and no model waits: nothing left to settle.
                endSettle()
            } else {
                releaseHeldModel()
                if dropSettle != nil { scheduleSettleCheck(at: settle.deadline) }
            }
            return
        }
        settle.refused = true
        dropSettle = settle
        if pending == nil, let last = lastModel {
            pending = last
            forgetShownModel()
        }
        pendingAnimated = true
        if pending != nil { applyPending() } else { endSettle() }
    }
}
#endif
