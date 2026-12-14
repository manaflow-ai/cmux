package import Foundation

/// Whether cmux-next opens live-mode Stripe pages. Enabled now that cmux NEXT live billing
/// is live (paid-product-DESIGN.md section 9). Turning it off refuses live checkout URLs
/// with `billing.live_off` before opening anything.
package nonisolated struct BillingLivePolicy: Sendable, Equatable {
    package let liveCheckout: Bool

    /// The value this build ships with.
    package static let shipped = BillingLivePolicy(liveCheckout: true)

    package func refuses(_ url: URL) -> Bool {
        !liveCheckout && StripeCheckoutMode(url: url) == .live
    }

    package init(liveCheckout: Bool) {
        self.liveCheckout = liveCheckout
    }
}
