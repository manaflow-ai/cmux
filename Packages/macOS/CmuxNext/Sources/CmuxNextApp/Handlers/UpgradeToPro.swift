import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextPages
import Foundation

@MainActor
struct UpgradeToPro {
    static let pricingURL = StaticURL.pricing.url

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("palette.pro.upgrade", run: { _ in
            LinkRouter.shared.open(pricingURL)
        })
        registry.bindEffect("billing.openPortal", effect: { _ in
            LinkRouter.shared.open(pricingURL)
            return .done
        })
    }
}
