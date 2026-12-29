public import CmuxNextPageContract

/// Bridges ``SettingsController`` to ``DiffSettingsAccess`` without extending the controller type.
@MainActor
public final class SettingsDiffAccess: DiffSettingsAccess {
    private let controller: SettingsController

    public nonisolated init(_ controller: SettingsController) {
        self.controller = controller
    }

    public var diffSettingsSection: JSONValue? {
        controller.fileRoot["diff"]
    }

    public func hasDiffSettingSchema(at path: [String]) -> Bool {
        SettingsSchema.descriptor(for: path) != nil
    }

    public func setDiffSetting(at path: [String], to value: JSONValue?) async throws {
        try await controller.setSetting(at: path, to: value, by: .caller("page"))
    }
}
