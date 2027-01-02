public import CmuxNextBrowserCore

/// What the organization locks in both engines, set by the App from the managed policy
/// (``BrowserSharedStores/managedLocks``). Read at each load, so a change holds from the next one;
/// each engine's `managedLocksChanged(from:)` handles the pages already open.
@MainActor
public final class BrowserManagedLocks {
    /// The pages that may load at all.
    public var origins: BrowserOriginPolicy = .none
    /// Nobody may proceed past a certificate warning (`DisableTLSTrustBypass`).
    public var refusesCertificateBypass = false

    init() {}
}
