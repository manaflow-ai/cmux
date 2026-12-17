/// A second copy of this build (`SingleInstanceGuard`'s `.launchBeside`, `CMUX_NEXT_ALLOW_SECOND_INSTANCE=1` beside a
/// running copy): the copy that runs first holds the build's Chromium profile, and `CefInitialize` fails on a profile
/// another process holds, after it asks that process to open a window. Chromium fails in this process from the start,
/// so no tab, preload, prewarm, password or passkey request starts it, and no launch prep rotates that copy's log; every
/// Chromium tab waits and says another copy uses the profile (``CEFUnavailableReason/profileInUse``, which
/// `CEFEngine.unavailableReason` reads from `CEFRuntime.refusedAsSecondCopy` from the first tab on, in any app language).
public struct CEFSecondCopy {
    public init() {}
    /// Called once in `main`, before anything asks for Chromium.
    @MainActor public static func refuseStart() {
        CEFRuntime.shared.state = .failed(Strings.cefProfileInUse)
        CEFRuntime.shared.refusedAsSecondCopy = true
    }

    /// An update hand-off's new copy (RFD 0082 path 1): the old copy holds the profile until it exits (`free`). Every
    /// start waits on it, and no preload maps or preps before it. Called once in `main`.
    @MainActor public static func waitForProfile(_ free: Task<Void, Never>) {
        profileFree = free
    }

    /// The old copy's hold on the profile while it lasts (``waitForProfile(_:)``): no preload starts meanwhile.
    @MainActor static var profileFree: Task<Void, Never>?

    /// Waits once for the old copy to free the profile; whether it waited (`CEFRuntime.start` then checks again).
    @MainActor static func waitedForProfile() async -> Bool {
        guard let free = profileFree else { return false }
        await free.value
        profileFree = nil
        return true
    }
}
