public import CmuxNextPageContract

@MainActor
extension SettingsController: DiffSettingsAccess {
    public var diffSettingsSection: JSONValue? {
        fileRoot["diff"]
    }

    public func hasDiffSettingSchema(at path: [String]) -> Bool {
        SettingsSchema.descriptor(for: path) != nil
    }

    public func setDiffSetting(at path: [String], to value: JSONValue?) async throws {
        try await setSetting(at: path, to: value, by: .caller("page"))
    }
}
