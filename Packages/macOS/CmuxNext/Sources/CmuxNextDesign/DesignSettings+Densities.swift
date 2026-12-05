public import CmuxNextDesignTokens

extension DesignSettings {
    /// Every density the user can pick: the built-ins, densest first, then the custom ones.
    public var availableDensities: [DensityTokens] { DensityPreset.allCases.map(\.tokens) + customDensities }
    /// The density with `id` among `availableDensities`.
    public func density(id: String) -> DensityTokens? { availableDensities.first { $0.id == id } }
}
