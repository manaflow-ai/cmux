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
}
