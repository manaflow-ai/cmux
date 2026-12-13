import Foundation

/// Whether this build buys or sells anything: Settings > Plan, the plans screen, setup's plans
/// page, Subscribe, Restore Purchases, Manage Subscription and every StoreKit call
/// (`Packages/iOS/CmuxMobileBilling`).
///
/// The first App Store version ships with none of it (Aziz, 2026-12-03: "hide everything IAP
/// related for now. We are not getting billing into the first version of our iOS app."). The
/// code stays; turning it back on is ``billingEnabled`` alone. What the cmux service grants an
/// account (a plan bought on the web) still applies: the service enforces it, and only the buying
/// and selling UI is gone.
///
/// One decision for the whole app: the composition root builds no `BillingModel` while this is
/// off (`CmuxMobileAuthModel.makeBillingModel`, `RootView`), so nothing reads StoreKit, and every
/// billing surface draws only with that model. The App Review gate reads ``billingEnabled`` from
/// this file (`cmux-next-ios/scripts/app_review_gate.py`, `billing_enabled`): while it is false,
/// the review notes promise no purchase.
public enum BillingGate {
    /// The one switch: false for v1. Release builds (TestFlight, App Store) use exactly this.
    public static let billingEnabled = false

    /// The DEBUG developer switch (``DevSwitches``): `devswitch.billing.enabled`, `off` or `on`.
    public static let switchName = "billing.enabled"

    /// The `UserDefaults` key the switch lives under (`devswitch.billing.enabled`). Its catalog
    /// entry is in ``DevSwitches/all`` (where `scripts/switch.sh` reads it), off by default.
    public static var switchKey: String { DevSwitches.key(switchName) }

    /// Whether this build is a developer build, where the switch applies. Release builds ignore it.
    #if DEBUG
    public static let readsDevSwitch = true
    #else
    public static let readsDevSwitch = false
    #endif

    /// Whether billing is on in this process now (``isEnabled(stored:readsDevSwitch:)`` over the stored switch).
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(stored: defaults.string(forKey: switchKey))
    }

    /// What a billing surface gets: the app's billing model while billing is on, nil while it is
    /// off. Every surface (Settings > Plan, setup's plans page, the DEBUG plans rig) reads the
    /// model through this, and draws nothing without one.
    public static func offered<Model>(_ model: Model?, enabled: Bool) -> Model? {
        enabled ? model : nil
    }

    /// The decision, pure: a release build always ``billingEnabled``; a developer build the
    /// switch's `on` or `off`, and ``billingEnabled`` for no or an unknown value.
    public static func isEnabled(stored: String?, readsDevSwitch: Bool = BillingGate.readsDevSwitch) -> Bool {
        guard readsDevSwitch else { return billingEnabled }
        switch stored {
        case "on": return true
        case "off": return false
        default: return billingEnabled
        }
    }
}
