import CmuxNextDesign

/// The launch's one window background write (`SettingsController.launchWindowBackgroundWrite`).
///
/// Only a new install starts on Glass (`CmuxConfigFile.LaunchFile.isNewInstall`): NEXT keeps its settings in
/// its own folder, so the first launch after an update from classic makes the settings file from nothing too,
/// and builds before this one (cmux 2.0.0, build 117) took that launch for a new install and wrote Material
/// Glass, turning the window the person had opaque translucent. An update's launch that
/// `LaunchFile.repairsUpdatedWindowBackground` takes that Glass back (``restoreUpdated(_:)``).
@MainActor enum LaunchWindowBackground {
    /// Starts the write `file` calls for, if any, in a task, so it reads the Ghostty blur after the launch
    /// that called `start` set its reader; it waits for `untilWritable` (`SettingsController.launchWrite`).
    static func start(_ settings: SettingsController, file: CmuxConfigFile.LaunchFile,
                      untilWritable: (@MainActor @Sendable () async -> Void)?) -> Task<Void, Never>? {
        guard file.isNewInstall || file.repairsUpdatedWindowBackground else { return nil }
        let newInstall = file.isNewInstall
        return Task { [weak settings] in
            guard let settings else { return }
            try? await SettingsController.launchWrite(after: untilWritable) {
                if newInstall { try await settings.startFreshInstallOnGlass() } else { try await restoreUpdated(settings) }
            }
        }
    }

    /// Takes back the Glass an earlier build wrote on an update's first launch
    /// (``WindowBackgroundSetting/updateRepairEdits(in:)``): unset is the Ghostty config's window, opaque
    /// unless the person made it translucent there. A managed key, an Opacity or another material stays, and so
    /// does Glass beside a Ghostty blur: that write was never made then, so the person chose it.
    static func restoreUpdated(_ settings: SettingsController) async throws {
        guard settings.managedKeys[WindowBackgroundSetting.materialPath.joined(separator: ".")] == nil,
              settings.ghosttyWindowMaterial == .unblurred else { return }
        var root = JSONValue.object([:])
        for path in [WindowBackgroundSetting.opacityPath, WindowBackgroundSetting.materialPath] {
            if let stored = try await settings.file.value(at: path) { root = SettingsController.replacing(path, with: stored, in: root) }
        }
        let edits = WindowBackgroundSetting.updateRepairEdits(in: root)
        guard !edits.isEmpty else { return }
        try await settings.file.edit(edits)
        await settings.reloadAfterWrite()
    }
}
