/// A capture fixture's machine status names (`debug.cloud_machine_fixture {status}`), moved out of the App.
extension SidebarMachine.Status {
    /// The sidebar's status names plus `starting`, which is the Cloud API spelling for the sidebar's `resuming`
    /// state. Keeping this mapping explicit rejects typos instead of silently rendering the connected state.
    public nonisolated init?(fixtureName raw: String) {
        switch raw {
        case "connected": self = .connected
        case "connecting": self = .connecting
        case "reconnecting": self = .reconnecting
        case "offline": self = .offline
        case "update-available", "updateAvailable": self = .updateAvailable
        case "update-required", "updateRequired": self = .updateRequired
        case "install-required", "installRequired": self = .installRequired
        case "installing": self = .installing
        case "auth-failed", "authFailed": self = .authFailed
        case "unreachable": self = .unreachable
        case "failed": self = .failed
        case "paused": self = .paused
        case "paused-idle", "pausedIdle": self = .pausedIdle
        case "pausing": self = .pausing
        case "starting", "resuming": self = .resuming
        case "deleting": self = .deleting
        default: return nil
        }
    }
}
