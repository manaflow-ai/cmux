import AppKit

extension IPhoneLiveCapture {
    /// Hands cmux's activation to the helper at `pid` so macOS shows its Camera dialog, as a click on the helper
    /// would: only while cmux is the active app (the person is in cmux, where the agent or Allow Camera asked).
    /// Returns cmux's pid, which the helper gives activation back to once the dialog is answered.
    @MainActor static func yieldFront(toHelper pid: Int32) -> Int32? {
        guard NSApp?.isActive == true, let helper = NSRunningApplication(processIdentifier: pid) else { return nil }
        NSApp.yieldActivation(to: helper)
        helper.activate(from: .current, options: [])
        return ProcessInfo.processInfo.processIdentifier
    }
}
