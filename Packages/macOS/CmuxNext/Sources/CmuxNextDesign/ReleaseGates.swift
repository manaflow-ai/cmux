/// The server release gates (`CmuxFeatureFlag.releaseGates`: `cloudRelease`, `particleInferenceRelease`,
/// `pricingRelease`), kept in ``DesignSettings/experiments`` beside the `experiments.*` switches: the App sets them
/// from `CmuxFeatureFlagsStore` at launch and on every refresh (``setReleaseGates(_:)``), the settings applier keeps
/// them, and a change repaints, so every page receives each one as an explicit `true` or `false` (``WebTheme``;
/// webviews/src/experiments/releaseFlags.ts: an explicit `false` hides) and hides or shows live. Native code reads
/// ``releaseGate(_:)``.
extension DesignSettings {
    /// Every gate's page key. Pages read a missing key as open, so each is always sent.
    public static let releaseGateNames: Set<String> = ["cloudRelease", "particleInferenceRelease", "pricingRelease"]
    /// What a gate reads before the App sets it: open in Debug builds (tests, previews), closed in Release builds.
    #if DEBUG
    public static let releaseGateFallback = true
    #else
    public static let releaseGateFallback = false
    #endif

    /// Whether gate `name` (`"cloudRelease"`) is open.
    public func releaseGate(_ name: String) -> Bool { !gatesClosedByPolicy.contains(name) && experiments[name] ?? Self.releaseGateFallback }

    /// Replaces every gate with `values` (the App's, each explicit), keeping the `experiments.*` switches.
    public func setReleaseGates(_ values: [String: Bool]) {
        let next = experiments.filter { !Self.releaseGateNames.contains($0.key) }.merging(values) { _, gate in gate }
        if next != experiments { experiments = next } // a refresh that changes no gate repaints nothing
    }

    /// The gates in `experiments`, for the settings applier to keep when it sets the switches again.
    public var releaseGates: [String: Bool] { experiments.filter { Self.releaseGateNames.contains($0.key) } }

    /// Every gate, explicitly: the App's value, else ``releaseGateFallback``.
    public var effectiveReleaseGates: [String: Bool] {
        Dictionary(uniqueKeysWithValues: Self.releaseGateNames.map { ($0, releaseGate($0)) })
    }

    /// `experiments.*` as pages receive them: the switches that are on, then every gate.
    public var pageExperiments: [String: Bool] { experiments.merging(effectiveReleaseGates) { _, gate in gate } }
}
