# In-app purchase archive, 2026-12-03

cmux for iPhone 1.0.0 ships without in-app purchases (Aziz, 2026-12-03: "hide everything IAP
related for now"; `BillingGate.billingEnabled = false`, #73884). Before the subscriptions were
detached from the 1.0.0 App Review submission, everything about them was archived here so
they can come back unchanged. Nothing was deleted in App Store Connect: product IDs can never
be reused once deleted, and a subscription that is attached to no submission is not reviewed.

App: **cmux**, bundle `com.cmux.app`, App Store Connect app `6783338052`.

## What is here

| Path | What |
|---|---|
| `manifest.json` | every file with its size and SHA-256, plus one summary row per product |
| `asc-manifest.json` | the archive script's own summary: group, products, state, period, review note, localizations, every territory's price, offers, review screenshot and promo image |
| `asc/subscription-groups.json` | the subscription group (`cmux Plans`) as App Store Connect returned it |
| `asc/in-app-purchases.json` | one-time in-app purchases (none) |
| `asc/groups/<group>/localizations.json` | the group's localized display names |
| `asc/groups/<group>/subscriptions/<productId>/` | per product: `subscription.json` (reference name, product ID, state, period, level, review note), `localizations.json` (display name and description per locale), `prices.json` (price per territory with its price point, customer price and proceeds), `availability.json` (territories), `introductory-offers.json`, `promotional-offers.json`, `offer-codes.json`, `win-back-offers.json`, `review-screenshot.json` and the review screenshot PNG, `images.json` and the promotional image PNG |
| `repo/CmuxBilling.storekit` | the StoreKit configuration the billing tests use (`Packages/iOS/CmuxMobileBilling/StoreKitTests/BillingStoreKitTests/`) |
| `repo/subscriptions/` | `cmux-next-ios/AppStoreReview/subscriptions/`: promo art (`promo-next_*.png`), the App Review screenshot (`review-plans.png`) and `records.json` |
| `repo/sandbox-purchase-mac.md` | the Sandbox purchase runbook |

The plans screen itself has no image assets: it is SwiftUI in `Packages/iOS/CmuxMobileBilling`
(`CmuxMobileBillingUI/MobilePlansView.swift`), which stays in the tree behind `BillingGate`.

## State when archived

All seven subscriptions in `cmux Plans` were `READY_TO_SUBMIT`. The 1.0.0 submission
(a334b604-3956-4911-bd57-ee9eba14753b) carried the group, `Max Monthly` (`com.cmux.app.max.monthly`) and
`Pro Monthly` (`com.cmux.app.pro.monthly`). Those three items were then removed from that submission;
the products themselves still exist.

## Restore

1. Turn billing back on in the app: `BillingGate.billingEnabled = true`
   (`cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/BillingGate.swift`), and make the review
   notes name the plans again (`app_review_gate.py` `iap.review-notes` flips with it).
2. The products still exist in App Store Connect under the same IDs. Check each one against
   `asc/groups/*/subscriptions/<productId>/` (`asc subscriptions view`, `asc api GET
   /v1/subscriptions/ID/prices`); if a field drifted, set it back from the archive
   (`asc subscriptions update`, `asc subscriptions pricing ...`, `asc subscriptions offers ...`).
3. If a review screenshot or promo image is gone, upload the archived PNG for that product.
4. Attach the subscriptions to the next app version's submission. The first subscriptions of an
   app must be added on the version page in App Store Connect (the API cannot add them).
5. Put the Terms of Use link and the auto-renewal terms back in front of the reviewer (3.1.2(c)):
   the description of every locale already links https://cmux.com/terms-of-service.
6. The server side (`APPLE_IAP_BUNDLE_IDS`, `APPLE_IAP_SANDBOX_ACCOUNT_EMAILS`) is described in
   `docs/billing/ios-in-app-purchases.md`; it was not changed.
