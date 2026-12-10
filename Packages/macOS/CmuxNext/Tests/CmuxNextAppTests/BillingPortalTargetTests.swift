@testable import CmuxNextAccounts
import Foundation
import Testing

/// Manage Billing's arguments: Buy credits asks for a pack's payment page and falls back to the billing page; seats
/// open the team's page.
@Suite struct BillingPortalTargetTests {
    static let portal = URL(string: "https://cmux.example.test/dashboard/billing")!

    @Test func theArgumentsNameTheTarget() {
        #expect(BillingPortalTarget(credits: nil, pack: nil, seats: nil) == .portal)
        #expect(BillingPortalTarget(credits: "any", pack: "pack_25", seats: nil) == .credits(pack: "pack_25"))
        #expect(BillingPortalTarget(credits: "any", pack: nil, seats: nil) == .credits(pack: nil))
        #expect(BillingPortalTarget(credits: "any", pack: "../../x?y", seats: nil) == .credits(pack: nil))
        #expect(BillingPortalTarget(credits: "any", pack: String(repeating: "a", count: 65), seats: nil) == .credits(pack: nil))
        #expect(BillingPortalTarget(credits: nil, pack: nil, seats: "add") == .seats)
        #expect(BillingPortalTarget(credits: nil, pack: nil, seats: "remove") == .seats)
        #expect(BillingPortalTarget(credits: nil, pack: nil, seats: "all") == .portal)
        #expect(BillingPortalTarget.seats.namesTeam)
        #expect(!BillingPortalTarget.credits(pack: "pack_10").namesTeam)
    }

    @Test func buyCreditsOpensThePaymentPageElseTheBillingPage() throws {
        let checkout = try #require(URL(string: "https://checkout.stripe.com/c/pay/cs_test_1"))
        let credits = BillingPortalTarget.credits(pack: "pack_25")
        #expect(credits.page(portal: Self.portal, checkout: checkout) == checkout)
        // The backend sells none here ("purchases are not available here"): the billing page.
        #expect(credits.page(portal: Self.portal, checkout: nil) == Self.portal)
        #expect(credits.page(portal: Self.portal, checkout: URL(string: "http://checkout.example.test/x")) == Self.portal)
        // No pack named, seats and the plain portal never open a payment page.
        #expect(BillingPortalTarget.credits(pack: nil).page(portal: Self.portal, checkout: checkout) == Self.portal)
        #expect(BillingPortalTarget.seats.page(portal: Self.portal, checkout: checkout) == Self.portal)
        #expect(BillingPortalTarget.portal.page(portal: Self.portal, checkout: checkout) == Self.portal)
    }

    @Test func aLivePaymentPageIsNotOpenedWhileLiveBillingIsOff() throws {
        let live = try #require(URL(string: "https://checkout.stripe.com/c/pay/cs_live_1"))
        let off = BillingLivePolicy(liveCheckout: false)
        #expect(BillingPortalTarget.credits(pack: "pack_25").page(portal: Self.portal, checkout: live, policy: off) == (off.refuses(live) ? Self.portal : live))
    }

    @Test func seatsOpenTheTeamsBillingPage() {
        #expect(Self.portal.deletingLastPathComponent().deletingLastPathComponent().billingPortal(team: "team_1")?.absoluteString
            == "https://cmux.example.test/dashboard/billing?team=team_1")
    }
}
