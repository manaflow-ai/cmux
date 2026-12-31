import AppKit
import CmuxNextWakeups
import QuartzCore

/// When a sidebar list makes the row views a group's first lift takes (`SidebarListView+SpareRow`).
///
/// A lifted open group's card grows back to the whole group when it lands, in row views of its own, while the rows
/// its lift brought into the window keep the group's (`SidebarListView.showLookRows`): between a lift and its drop
/// the list needs a window of row views more than it shows. After a first drag they wait parked
/// (`SidebarListView.removeCard`). Before it they were made while the drag was held, one a frame, and a drop before
/// the last one made the rest in its own turn (user, 2026-12-08: an open group's drag has "a considerable delay
/// before the drag follows my cursor for the first time", spelling corrected). The list now makes them ahead, once
/// it and the person are quiet, and keeps them out of the window (`SidebarRowViewPool.idleSpares`).
///
/// Quiet: the list took no row view for `quiet` seconds, no mouse button is down, and the session saw no input of
/// any kind for as long. While this app is not the active one the person's keys and pointer are another app's, and
/// only a scroll wheel counts: it turns the window under the pointer, active or not. The views are made one a
/// run-loop pass, after its frame, and the times are read before each, so the first input ends the making before
/// the next view. One deadline waits for quiet (`DemandTimer`); its fire asks the list again, and the list waits
/// once more while a time is too new. No deadline is pending once the views are there, or while the list does not
/// show: a sidebar at rest wakes nothing.
@MainActor final class SidebarIdleRowViews {
    /// How long the list must have taken no row view, and the person given no input, before one is made for later.
    static let quiet: TimeInterval = 0.7

    private let timer = DemandTimer(owner: "sidebar.idle-row-views")
    /// When the list last took a row view for a row (`SidebarListView.dequeue`).
    private var lastWork: CFTimeInterval = 0
    /// What the pending deadline runs.
    private var ask: (@MainActor () -> Void)?
    /// Whether a deadline is pending.
    var isWaiting: Bool { ask != nil }

    /// A test's answer to `isQuiet`.
    var answer: (@MainActor () -> Bool)?
    /// Whether deadlines run: the app's event loop does. A test has none and asks the list by hand.
    var runs: @MainActor () -> Bool = { NSApp?.isRunning ?? false }

    /// The list took a row view for a row now.
    func noteWork() { lastWork = CACurrentMediaTime() }

    /// Whether the list and the person are quiet now. Never with no event loop running, unless a test answers.
    var isQuiet: Bool {
        if let answer { return answer() }
        guard let app = NSApp, app.isRunning, CACurrentMediaTime() - lastWork >= Self.quiet,
              NSEvent.pressedMouseButtons == 0 else { return false }
        // `kCGAnyInputEventType` (`~0`, a C macro Swift does not import): without it the answer is "just now".
        let kind: CGEventType? = app.isActive ? CGEventType(rawValue: ~0) : CGEventType.scrollWheel
        guard let kind else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: kind) >= Self.quiet
    }

    /// Runs `ask` once, `quiet` seconds from now, unless a deadline is already pending.
    func wait(_ ask: @escaping @MainActor () -> Void) {
        guard self.ask == nil, runs() else { return }
        self.ask = ask
        timer.schedule(after: .milliseconds(Int(Self.quiet * 1000))) { @MainActor [weak self] in
            guard let self, let ask = self.ask else { return }
            self.ask = nil
            ask()
        }
    }
}
