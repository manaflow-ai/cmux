# User subscription plan badge across Account menu, Settings > Accounts, and Billing

- Section: Account & Billing
- Mac shows: the signed-in user's resolved subscription plan (`Free`, `Plus`, `Pro`, `Max`, `Team`, normalizing `cmux_next_*` and `next_*` ids and defaulting unsubscribed accounts to `Free`) as a themed pill badge on the sidebar account menu row (`GlassMenuBadgeView`), on the macOS menu bar account row (`NSMenuItemBadge`), in Settings > Accounts next to `cmux Account` with the full product name in the subtitle, in Settings > Accounts > Billing, and on the Cloud account panel; `GET /v1/billing/summary` also reads `cmuxNextPlan` so the console billing view shows cmux NEXT subscribers instead of `Free`
- Phone: not yet wired on iOS Settings / Account sheet; `CMUXAuthPlan` and `CMUXAuthUser.plan` in shared `CMUXAuthCore` are ready for iOS to consume directly
- State: missing
- Notes: Phone follow-up: render `CMUXAuthPlan.resolve(...)` badge on the iOS account row and billing summary, using the shared `CMUXAuthCore` plan resolver added here.
