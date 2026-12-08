package import CmuxNextCodeRouter
package import Foundation

/// The one upgrade path every paywall in the app takes (plans/cmux-next/paid-plans-DESIGN.md §2):
/// the Cloud create gate, the Cloud server's refusal, the palette's upgrade, and the
/// model router's "See plans". Signed-in upgrades request a page for the app's account.
/// Signed-out NEXT upgrades start at web sign-in. Both handoffs carry this app's return scheme.
/// If checkout is unavailable, open the refusal link or pricing. Mark the upgrade pending
/// so the welcome step can appear when the account's plan changes (``PaidPlanOnboarding``).
@MainActor
package struct PaidPlanUpgrade {
    /// Which paywall asked (logs only; every source takes the same path).
    package enum Source: String, Sendable { case palette, cloudCreate, cloudRefusal, inference, settings }

    /// What opened.
    package enum Outcome: Equatable, Sendable {
        case checkout(URL)
        case pricing(URL)
    }

    /// A Checkout page for `plan` returning to `scheme`; nil when no account is signed in.
    package var checkout: (@MainActor (_ plan: String, _ scheme: String) async throws -> URL)?
    package var open: @MainActor (URL) -> Void
    /// This build's callback scheme (`cmux-next`, `cmux-dev-<tag>`, ...).
    package var scheme: String
    package var onboarding: PaidPlanOnboarding
    /// The pricing page (the app's `StaticURL.pricing`).
    package var pricing: URL
    /// The billing web origin for the sign-in handoff when the app has no account session.
    package var web: URL?

    package init(checkout: (@MainActor (_ plan: String, _ scheme: String) async throws -> URL)?, open: @escaping @MainActor (URL) -> Void,
                 scheme: String, onboarding: PaidPlanOnboarding, pricing: URL, web: URL? = nil) {
        self.checkout = checkout
        self.open = open
        self.scheme = scheme
        self.onboarding = onboarding
        self.pricing = pricing
        self.web = web
    }

    package static let nextPlans = ["next_plus", "next_pro", "next_max"]

    /// The plan named by the action, or NEXT Pro for a generic NEXT upgrade.
    package static func plan(_ named: String?) -> String {
        guard let named, ["go", "pro", "max"].contains(named) || nextPlans.contains(named) else {
            return BillingCheckoutRequest.defaultNextPlan
        }
        return named
    }

    @discardableResult
    package func start(plan: String = BillingCheckoutRequest.defaultNextPlan, source: Source, fallback: URL? = nil) async -> Outcome {
        onboarding.markPending(plan)
        if let checkout {
            if let url = try? await checkout(plan, scheme), Self.opens(url) {
                open(url)
                return .checkout(url)
            }
        } else if Self.nextPlans.contains(plan), let page = web?.billingCheckout(plan: plan, scheme: scheme) {
            open(page)
            return .checkout(page)
        }
        let page = fallback ?? pricing
        open(page)
        return .pricing(page)
    }

    /// A Stripe Checkout page allowed by ``BillingLivePolicy/shipped``, or a cmux.com page
    /// (an already-active plan's dashboard). Never a host the app does not know.
    package static func opens(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", !BillingLivePolicy.shipped.refuses(url) else { return false }
        switch StripeCheckoutMode(url: url) {
        case .test: return true
        case .live: return BillingLivePolicy.shipped.liveCheckout
        case .unknown:
            let host = url.host?.lowercased() ?? ""
            return host == "cmux.com" || host.hasSuffix(".cmux.com")
        }
    }

    /// The checkout over cmux.com's native route (`POST /api/billing/checkout`, the CLI's `billing.checkout`) as the
    /// account `client` signs in, returning to `scheme`.
    package static func cmuxComCheckout(_ client: CodeRouterClient) -> @MainActor (String, String) async throws -> URL {
        { plan, scheme in
            let body = try BillingCheckoutRequest(plan: plan, team: nil, scheme: scheme).body
            let data = try await client.request("POST", "/api/billing/checkout", body: body)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = object["url"] as? String, let url = URL(string: raw) else { throw URLError(.badServerResponse) }
            return url
        }
    }
}
