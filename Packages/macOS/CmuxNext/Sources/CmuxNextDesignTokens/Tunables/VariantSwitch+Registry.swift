// The variant switches of this build (VariantSwitch.swift; plans/cmux-next/debug-settings.md,
// "Variants"). A lane whose implementation competes with another adds its switch here: one
// `public static let` and its line in `all`, each on its own line and in name order, so two lanes
// adding switches touch different lines. Its call site reads `VariantSwitch.<name>.current`.
// Remove the switch, and the losing implementation, once the person picks one.

nonisolated extension VariantSwitch {
    /// Every switch: Debug Settings > Variants and `cmux debug variants` list these. Empty until a lane
    /// adds one; no placeholder switch ships.
    public static let all: [VariantSwitch] = []
}
