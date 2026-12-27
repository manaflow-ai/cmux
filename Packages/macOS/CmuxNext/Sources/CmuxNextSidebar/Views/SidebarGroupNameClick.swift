import AppKit
import CmuxNextWakeups

/// Coordinates single-click collapse vs double-click in-place rename on a group header's name:
/// - Clicks outside the name text (bar, chevron, icon) fold immediately (0 ms).
/// - Fast double-clicks on the name (within ``fastDisambiguationCap``, measured from mouse-down)
///   cancel the waiting fold so no row moves (`SidebarRenameInPlaceTests`).
/// - Single clicks on the name fold without waiting out macOS's full `NSEvent.doubleClickInterval`
///   (500 ms default): the wait is measured from mouse-down, capped at ``fastDisambiguationCap``
///   (220 ms), and flushes immediately once the pointer moves past ``SidebarPress/dragThreshold`` or
///   exits the list.
/// - Slower double-clicks that still land within macOS's full `NSEvent.doubleClickInterval` after
///   the early fold ran automatically revert that fold and open in-place rename.
@MainActor final class SidebarGroupNameClick {
    /// Upper bound on how long a single click on the name waits before folding (from mouse-down).
    static let fastDisambiguationCap: TimeInterval = 0.22

    enum TakeResult: Equatable {
        case none
        /// Cancelled a still-waiting fold before it ran (zero layout shift).
        case cancelledPending
        /// Reverted an early fold that had already flushed within the double-click window.
        case revertedRecentFold
    }

    private struct Pending {
        let group: GroupID
        let anchorPoint: NSPoint
        let downTimestamp: TimeInterval
        let fullWindow: TimeInterval
        let fold: @MainActor () -> Void
    }

    private struct RecentFold {
        let group: GroupID
        let deadline: TimeInterval
        let revert: @MainActor () -> Void
    }

    private let fastDelayProvider: () -> TimeInterval
    private let doubleClickIntervalProvider: () -> TimeInterval
    private let timer: DemandTimer
    private var pending: Pending?
    private var recentFold: RecentFold?

    init(
        fastDelay: (() -> TimeInterval)? = nil,
        doubleClickInterval: @escaping () -> TimeInterval = { NSEvent.doubleClickInterval },
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.doubleClickIntervalProvider = doubleClickInterval
        self.fastDelayProvider = fastDelay ?? { min(doubleClickInterval(), Self.fastDisambiguationCap) }
        timer = DemandTimer(owner: "sidebar.groupNameClick", clock: clock)
    }

    /// A fold waits for a second click.
    var isWaiting: Bool { pending != nil }

    /// Runs `fold` for `group` once the remaining fast disambiguation window from `downTimestamp`
    /// elapses, unless a second click cancels it or pointer movement flushes it sooner.
    func schedule(
        _ group: GroupID,
        at anchorPoint: NSPoint = .zero,
        downTimestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        fold: @escaping @MainActor () -> Void
    ) {
        flush(now: now)
        recentFold = nil
        let fullWindow = max(0, doubleClickIntervalProvider())
        let fastWindow = max(0, min(fullWindow, fastDelayProvider()))
        let elapsed = max(0, now - downTimestamp)
        let remaining = fastWindow - elapsed
        pending = Pending(
            group: group,
            anchorPoint: anchorPoint,
            downTimestamp: downTimestamp,
            fullWindow: fullWindow,
            fold: fold
        )
        if remaining <= 0 {
            flush(now: now)
            return
        }
        timer.schedule(after: .seconds(remaining)) { @MainActor [weak self] in
            self?.flush()
        }
    }

    /// Flushes a waiting fold immediately once the pointer moves past the jitter threshold
    /// (`SidebarPress.dragThreshold`), since an intentional double-click stays near click 1.
    func pointerMoved(to point: NSPoint, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let pending else { return }
        if SidebarPress.movedPastThreshold(from: pending.anchorPoint, to: point) {
            flush(now: now)
        }
    }

    /// Handles a second click on `group`'s name: cancels a waiting fold, or reverts an early fold
    /// if click 2 still landed inside macOS's full double-click interval.
    @discardableResult
    func take(_ group: GroupID, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TakeResult {
        if let pending, pending.group == group {
            timer.cancel()
            self.pending = nil
            recentFold = nil
            return .cancelledPending
        }
        if let recent = recentFold, recent.group == group, now <= recent.deadline {
            recentFold = nil
            recent.revert()
            return .revertedRecentFold
        }
        recentFold = nil
        return .none
    }

    /// Drops any late double-click recovery window once another interaction takes over.
    func clearRecentFold() {
        recentFold = nil
    }

    /// Folds the waiting group now: the fast interval ended, the pointer moved away, or another
    /// press came first. Retains a late double-click recovery window until `downTimestamp + fullWindow`.
    func flush(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let pending else { return }
        timer.cancel()
        self.pending = nil
        let deadline = pending.downTimestamp + pending.fullWindow
        if now < deadline {
            recentFold = RecentFold(group: pending.group, deadline: deadline, revert: pending.fold)
        } else {
            recentFold = nil
        }
        pending.fold()
    }
}
