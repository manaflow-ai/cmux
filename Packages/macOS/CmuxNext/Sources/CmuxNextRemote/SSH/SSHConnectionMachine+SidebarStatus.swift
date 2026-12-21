extension SSHConnectionMachine.Status {
    /// An SSH machine header's status raw value (`SidebarMachine.Status.rawValue`) from its link status
    /// and its daemon (`startupFailed`: daemon gave up after SSH reached the machine, cx-zdh8;
    /// `retriesSpent`: a later reconnect gave up, HQ #4877 G4).
    public func sidebarStatusRawValue(startupFailed: Bool, daemonConnected: Bool,
                                      compatibilityLevel: String?, retriesSpent: Bool = false) -> String {
        switch self {
        case .offline: "offline"
        case .installing: "installing"
        case .reconnecting: daemonConnected || !retriesSpent ? "reconnecting" : "offline"
        case .authFailed, .hostKeyUntrusted: "authFailed"
        case .unreachable: "unreachable"
        case .needsInstall(.protocolMismatch), .needsInstall(.refused(.protocolOlder)): "updateRequired"
        case .needsInstall(.refused(.protocolNewer)): "failed"
        case .needsInstall, .installFailed: "installRequired"
        case .failed: daemonConnected ? "connected" : "failed"
        case .connecting, .connected:
            daemonConnected ? (compatibilityLevel == "limited" ? "updateAvailable" : "connected")
                : (compatibilityLevel == "incompatible" && startupFailed ? "updateRequired" : startupFailed ? "failed" : retriesSpent ? "offline" : "connecting")
        }
    }
}
