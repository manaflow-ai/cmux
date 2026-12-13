#if os(iOS)
// Its own file: StoreKit's `AppStore` would clash with CmuxMobileModel's
// `AppStore` in files that import both.
import CmuxMobileModel
import StoreKit
import UIKit

/// Apple's own subscription management sheet
/// (`AppStore.showManageSubscriptions(in:)`), or Apple's subscriptions page
/// when StoreKit cannot show it (no foreground window scene, no App Store
/// account, an error). While billing is off (``BillingGate``, v1) it opens
/// Apple's page without calling StoreKit: Delete Account still tells a
/// subscriber where to cancel (5.1.1(v)), and nothing else reads StoreKit.
@MainActor
func openAppStoreSubscriptionManagement(fallback: URL, billingEnabled: Bool = BillingGate.isEnabled()) async {
    guard billingEnabled else {
        await UIApplication.shared.open(fallback)
        return
    }
    let scene = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .first { $0.activationState == .foregroundActive }
    if let scene {
        do {
            try await AppStore.showManageSubscriptions(in: scene)
            return
        } catch {}
    }
    await UIApplication.shared.open(fallback)
}
#endif
