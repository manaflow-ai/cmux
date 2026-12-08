import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextCloudUI
import Foundation

/// Upgrade to cmux Pro (`palette.pro.upgrade`): the one paid-plan path (``PaidPlanUpgrade``), a
/// Checkout page on cmux.com that returns to this app, else the pricing page (the app takes no
/// payment itself). From the palette or the menu (no `plan`, no `source`) it first shows the Cloud
/// plans as a sheet on the active window (``CloudPricingSheet``); its Get <plan> takes the same path.
@MainActor
struct UpgradeToPro {
    static let pricingURL = StaticURL.pricing.url
    /// The one pricing sheet of the app.
    private static var pricingSheet: CloudPricingSheet?

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("palette.pro.upgrade", run: { invocation in
            let services = context.services
            if invocation["plan"] == nil, invocation["source"] == nil, let window = services.windows.active?.window,
               sheet(services).present(in: window) {
                return
            }
            // The agent pane's Add Credits… names the model router's paywall; the source is for logs only.
            let source = invocation["source"]?.stringValue.flatMap(PaidPlanUpgrade.Source.init(rawValue:)) ?? .palette
            // task-owner: one upgrade start; ends when the page opened
            Task { await services.paidPlanUpgrade().start(plan: PaidPlanUpgrade.plan(invocation["plan"]?.stringValue), source: source) } // the pricing card's Subscribe names Pro or Max
        })
        // Manage Billing: the page `cmux billing portal` opens, where its `--open auto` opens it. The billing card's
        // Buy credits (`credits`, `pack`) asks the Cloud control plane for that pack's payment page first and opens the
        // billing page when it sells none here; Add or Remove seats (`seats`) opens the active team's billing page.
        registry.bindEffect("billing.openPortal", effect: { invocation in
            let services = context.services
            let target = BillingPortalTarget(credits: invocation["credits"]?.stringValue, pack: invocation["pack"]?.stringValue,
                                             seats: invocation["seats"]?.stringValue)
            let team = target.namesTeam ? services.cloud.auth.teamID : nil
            guard let portal = services.cloud.configuration.authWebOrigin.billingPortal(team: team) else { return .refused(BillingStrings.badResponse) }
            let inference = services.cloud.isSignedIn ? services.cloud.includedInference : nil
            // action-wait-allow: the pack's payment page is one network call; where the page opens waits on the browser profile's Stripe Link session read.
            return .waiting(.network) {
                var checkout: URL?
                if let pack = target.pack, let inference { checkout = await inference.checkoutURL(pack: pack, returnTo: portal) }
                let url = target.page(portal: portal, checkout: checkout)
                return (try? await AppControl.openBillingPage(url, .auto, services)) == nil ? ActionWorkFailure(BillingStrings.badResponse) : nil
            }
        })
    }

    /// The pricing sheet: Get <plan> opens that plan's checkout, See all plans the pricing page.
    private static func sheet(_ services: AppServices) -> CloudPricingSheet {
        if let pricingSheet { return pricingSheet }
        let made = CloudPricingSheet(subscribe: { [weak services] plan in
            guard let services else { return }
            // task-owner: one upgrade start; ends when the page opened
            Task { await services.paidPlanUpgrade().start(plan: PaidPlanUpgrade.plan(plan), source: .palette) }
        }, seeAll: { [weak services] in
            guard let upgrade = services?.paidPlanUpgrade() else { return }
            upgrade.open(upgrade.pricing)
        })
        pricingSheet = made
        return made
    }
}
