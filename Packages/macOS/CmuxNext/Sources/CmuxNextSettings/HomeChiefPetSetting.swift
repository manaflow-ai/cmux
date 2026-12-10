/// The schema owns the path and the default. The floating window and its menu read the effective setting together.
public nonisolated struct HomeChiefPetSetting {
    public nonisolated init() {}

    public static let key = configPath.joined(separator: ".")

    @MainActor public static func isEnabled(in settings: SettingsController) -> Bool {
        SettingsSchema.descriptor(for: configPath)?.effectiveValue(in: settings.snapshot.root)?.boolValue ?? fallback
    }
}
