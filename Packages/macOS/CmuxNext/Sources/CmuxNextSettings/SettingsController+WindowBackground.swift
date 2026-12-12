import CmuxNextDesign

/// Settings > Window Background: Material "Ghostty" (both keys unset) takes
/// opacity and blur from the Ghostty config. Moving Opacity leaves Ghostty for
/// the material its blur gives; resetting Opacity returns that material to
/// Ghostty (a material the user chose stays), and resetting Material resets both.
/// Every writer (the page, the palette, the socket's `settings.set`) and the
/// page's live preview share this rule (`WindowBackgroundSetting.linkedEdits`).
extension SettingsController {
    /// The material the config files' own `background-blur` gives (`ghosttyBackgroundBlur`).
    var ghosttyWindowMaterial: WindowMaterialChoice {
        WindowMaterialChoice(ghosttyBlur: ghosttyBackgroundBlur?() ?? 0)
    }

    /// The linked window background edits for writing `value` at `path`, read against `root`;
    /// a managed key is never written. Turning a background picture on from `none` clears an opaque
    /// `backgroundOpacity: 1` left by selecting `none` so the chosen picture renders immediately.
    func windowBackgroundLinkedEdits(writing path: [String], value: JSONValue?,
                                     in root: JSONValue) -> [(path: [String], value: JSONValue?)] {
        if path == BackdropSelectionSetting.configPath, let raw = value?.stringValue, raw != "none" {
            let previous = root.value(at: BackdropSelectionSetting.configPath)?.stringValue
            if (previous == nil || previous == "none"), root.value(at: WindowBackgroundSetting.opacityPath)?.doubleValue == 1 {
                let clearOpacity: [(path: [String], value: JSONValue?)] = [(WindowBackgroundSetting.opacityPath, nil)]
                let linked = WindowBackgroundSetting.linkedEdits(writing: WindowBackgroundSetting.opacityPath, value: nil,
                                                                 in: root, ghosttyMaterial: ghosttyWindowMaterial)
                return (clearOpacity + linked).filter { managedKeys[$0.path.joined(separator: ".")] == nil }
            }
            return []
        }
        return WindowBackgroundSetting.linkedEdits(writing: path, value: value, in: root, ghosttyMaterial: ghosttyWindowMaterial)
            .filter { managedKeys[$0.path.joined(separator: ".")] == nil }
    }

    /// A fresh install's first launch: the window starts on Glass
    /// (`WindowBackgroundSetting.freshInstallEdits`). A managed key, an MDM or team default, a
    /// window background already in cmux.json or a Ghostty blur keeps the window as it is.
    func startFreshInstallOnGlass() async throws {
        let key = WindowBackgroundSetting.materialPath.joined(separator: ".")
        guard managedKeys[key] == nil, !layerBelowFileSets(key) else { return }
        var root = JSONValue.object([:])
        for path in [WindowBackgroundSetting.opacityPath, WindowBackgroundSetting.materialPath] {
            if let stored = try await file.value(at: path) { root = Self.replacing(path, with: stored, in: root) }
        }
        for edit in WindowBackgroundSetting.freshInstallEdits(in: root, ghosttyMaterial: ghosttyWindowMaterial) {
            if let value = edit.value { try await set(value, at: edit.path) }
        }
    }

    /// The Plain Backgrounds edit for the person's Opacity or Material write (#44894): a window they
    /// ask to see through (opacity under 1, or a blur) draws only with `ui.reducedBackgrounds` off,
    /// so that write turns it off too instead of saving a value the window never draws. Off is the
    /// default, so the key goes; a theme file that turns it on gets an explicit `false` over it.
    /// None for an agent or palette caller, a managed key, Plain Backgrounds already off, or a
    /// write that leaves the window opaque.
    func plainBackgroundsOffEdits(writing path: [String], value: JSONValue?,
                                  by writer: SettingWriter) -> [(path: [String], value: JSONValue?)] {
        let key = ReducedBackgroundsSetting.configPath.joined(separator: ".")
        guard writer == .user, snapshot.reducedBackgrounds, managedKeys[key] == nil, let value,
              Self.asksForSeeThrough(path, value) else { return [] }
        return [(ReducedBackgroundsSetting.configPath, setsInThemeFile(key) ? .bool(false) : nil)]
    }

    /// Whether writing `value` at `path` asks for a window the desktop shows through.
    nonisolated static func asksForSeeThrough(_ path: [String], _ value: JSONValue) -> Bool {
        switch path {
        case WindowBackgroundSetting.opacityPath: (value.doubleValue ?? 1) < 1
        case WindowBackgroundSetting.materialPath: value.stringValue.map { $0 != "none" } ?? false
        default: false
        }
    }

    /// The linked edits for a write, read against `file` (the settings file's parsed document).
    func windowBackgroundLinkedEdits(writing path: [String], value: JSONValue?, inFile file: JSONValue) -> [(path: [String], value: JSONValue?)] {
        let keys = [WindowBackgroundSetting.opacityPath, WindowBackgroundSetting.materialPath, BackdropSelectionSetting.configPath]
        guard keys.contains(path) else { return [] }
        var root = JSONValue.object([:])
        for key in keys {
            if let stored = file.value(at: key) { root = Self.replacing(key, with: stored, in: root) }
        }
        return windowBackgroundLinkedEdits(writing: path, value: value, in: root)
    }
}
