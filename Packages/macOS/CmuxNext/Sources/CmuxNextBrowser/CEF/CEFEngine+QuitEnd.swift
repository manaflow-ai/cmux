public import AppKit

extension CEFRuntime {
    /// CefShutdown ran in this quit: Chromium's objects are gone.
    var engineStopped: Bool { shutdownSequence?.phase == .engineStopped }
}

extension CEFEngine {
    /// The end of a quit whose CefShutdown ran (#70226): AppKit's terminate, after the quit's reply, waits for its
    /// persistent window state in a run-loop pass (`-[NSPersistentUIManager _waitForPendingChangesToFinish]`), and a
    /// timer Chromium queued (`performSelector:afterDelay:`) fired there into the stopped engine: SIGSEGV in CEF. This
    /// ends the process as that terminate would (willTerminate, then `exit(0)`) with no run-loop pass between. A quit
    /// that skipped CefShutdown (timeout, an update's relaunch) returns and replies to AppKit as before.
    @MainActor
    public func endProcessIfEngineStopped() {
        guard CEFRuntime.shared.engineStopped else { return }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        exit(0)
    }
}
