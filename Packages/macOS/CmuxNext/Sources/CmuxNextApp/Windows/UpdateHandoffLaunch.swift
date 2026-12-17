import CmuxNextUpdater

/// The App's part of an update hand-off's new copy (``UpdateHandoffArrival``, RFD 0082 path 1): Home stays held while
/// it runs, and as the saved windows finish restoring it reads the panes, then tells the old copy the restore ended,
/// and `shown` once every pane drew.
@MainActor
enum UpdateHandoffLaunch {
    /// An update hand-off's new copy keeps Home held until its first page drew (HomeHostView): its window swaps in
    /// over the old copy's only then, so the swap never shows Home's first-run panel still hidden (RFD 0082).
    static var holdsHome: Bool { UpdateHandoffArrival.current != nil }

    /// Called once the window manager's restore ended (WindowManager's finish); does nothing outside a hand-off.
    static func restoreEnded(_ manager: WindowManager) {
        guard let arrival = UpdateHandoffArrival.current else { return }
        let services = manager.services
        arrival.readPanes(of: services)
        let phase = switch manager.restorePhase { case .restoring: "restoring"; case .waitingLaunch: "waiting_launch"; case .restored: "restored"; case .gaveUp: "gave_up" }
        let windows = manager.controllers.count, reveal = services.launchReveal
        // A Home still drawing its first page holds the ready (at most its reveal deadline): the old copy's
        // window stays until the new one shows Home's page, never an empty Home (RFD 0082).
        if reveal.isHeld(.home) {
            DebugTimings.markLaunch("handoff.ready_waits_home")
            reveal.whenReady(.home, orAfter: .milliseconds(1500)) { arrival.restoreEnded(phase: phase, windows: windows) }
        } else {
            arrival.restoreEnded(phase: phase, windows: windows)
        }
    }
}
