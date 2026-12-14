import Foundation

extension DevSwitch {
    /// Setup's permissions page (T14 prototype, Aziz 2026-12-04): after Connect your Mac, a page that turns on
    /// extra permissions up front (folders on every Mac, notifications, sign-ins from Macs, the local network).
    /// Four ways to ask, one picked here; off: setup as it was (its own notifications page). The page in each
    /// variant: `CmuxMobileOnboarding/PermissionsOnboardingPage.swift`; Settings > Developer > Permissions Page…
    /// shows the picked one on a phone that finished setup.
    public static let onboardingPermissions = DevSwitch("onboarding.permissions", title: "Permissions Page", default: "off", [
        "off": "Off", "checklist": "Checklist (recommended)", "cards": "Cards", "recommended": "Recommended", "minimal": "Minimal",
    ])
}
