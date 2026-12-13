/// Whether a window that asks for a workspace of a Cloud machine waits for it (a relaunch: the machine list or its
/// daemon still loading) instead of replacing the request (`WindowController.showWorkspace`).
public struct CloudWorkspaceWait: Sendable, Equatable {
    /// Signed in to Cloud, or the sign-in is still restoring.
    public var signedIn: Bool
    /// The account's machine list has loaded.
    public var machinesLoaded: Bool
    /// Whether the machine runs (or starts); nil when it has no session.
    public var machineLive: Bool?
    /// Its daemon's tree is mirrored.
    public var mirrored: Bool

    public init(signedIn: Bool, machinesLoaded: Bool, machineLive: Bool?, mirrored: Bool) {
        self.signedIn = signedIn
        self.machinesLoaded = machinesLoaded
        self.machineLive = machineLive
        self.mirrored = mirrored
    }

    /// Waits while signed in and the list has not loaded, or while the machine runs and its tree is not mirrored yet.
    public var waits: Bool {
        guard signedIn else { return false }
        guard machinesLoaded else { return true }
        guard let machineLive else { return false }
        return machineLive && !mirrored
    }
}
