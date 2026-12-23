import AppKit
import CmuxNextWakeups

/// An accessibility client (VoiceOver, a UI test, a password manager or window tool) read the list's children: the list
/// realizes its row views as today, so the client reads the same elements, labels and actions (they still draw
/// nothing). They stay while VoiceOver runs or reads keep coming, and go `hold` after the last read.
/// Regression: the first read realized the rows for good, so any client that once looked at the window left the Metal
/// list doing today's per-row work as well as its own (verifier pass 1, item 9).
@MainActor
final class SidebarMetalAccessibilityHold {
    static let hold: Duration = .seconds(10)

    /// Whether VoiceOver runs (a test's answer, or the system's).
    var voiceOverIsOn: () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    /// When a client last read the list's children, on `clock`.
    private(set) var readAt: ContinuousClock.Instant?
    private let clock: ContinuousClock
    private let timer: DemandTimer
    private weak var owner: SidebarMetalList?

    init(owner: SidebarMetalList, clock: ContinuousClock = ContinuousClock()) {
        self.owner = owner
        self.clock = clock
        timer = DemandTimer(owner: "sidebar-metal-accessibility-hold", clock: clock)
    }

    /// A client read the children: the rows' views are made now if they were not, and kept `hold` past this read.
    func read() {
        readAt = clock.now
        guard let owner, !owner.realizesRows, let list = owner.list else { return }
        owner.realizesRows = true
        list.realizeVisibleRows()
        scheduleRelease()
    }

    private func scheduleRelease() {
        timer.schedule(after: Self.hold, reason: "accessibility hold ended") { @MainActor [weak self] in
            self?.release()
        }
    }

    /// Gives the rows' views back once no client has read the list for `hold` and VoiceOver is off; otherwise looks
    /// again later. Returns whether it gave them back.
    @discardableResult
    func release(at now: ContinuousClock.Instant? = nil) -> Bool {
        guard let owner, owner.realizesRows, let list = owner.list else { return false }
        let now = now ?? clock.now
        guard !voiceOverIsOn(), let readAt, now - readAt >= Self.hold else {
            scheduleRelease()
            return false
        }
        owner.realizesRows = false
        list.realizeVisibleRows()
        owner.statesChanged()
        return true
    }
}
