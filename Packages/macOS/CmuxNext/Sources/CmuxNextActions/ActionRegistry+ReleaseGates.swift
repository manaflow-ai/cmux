// The server release gates (cmux NEXT's `CmuxFeatureFlag.releaseGates`): while one is closed, its actions leave every
// surface (the palette, menus, context menus, shortcuts) and a CLI or MCP run is refused.
extension ActionRegistry {
    /// Upgrade to cmux Pro, Billing and Usage & Billing: off while pricing's gate is closed.
    public static let pricingActionIDs: Set<ActionID> = ["palette.pro.upgrade", "billing.openPortal", "usage.open"]

    /// Every Cloud action (``ActionFeature/feature(of:)``'s `cloud` rule, so a new one is covered with no edit) leaves
    /// while `cloudOpen` is false; every ``pricingActionIDs`` action while `pricingOpen` is false.
    public func addReleaseGates(cloudOpen: @escaping @MainActor () -> Bool, pricingOpen: @escaping @MainActor () -> Bool) {
        addSettingOffReason { [weak self] id in
            guard !cloudOpen(), let descriptor = self?.descriptor(for: id), ActionFeature.feature(of: descriptor) == .cloud else { return nil }
            return String(localized: "releaseGate.cloud.off", defaultValue: "cmux Cloud is not available yet.", table: "CloudSessionActions", bundle: .localizedModule)
        }
        addSettingOffReason(Self.pricingActionIDs) {
            pricingOpen() ? nil : String(localized: "releaseGate.pricing.off", defaultValue: "cmux plans are not available yet.", table: "CloudSessionActions", bundle: .localizedModule)
        }
    }
}
