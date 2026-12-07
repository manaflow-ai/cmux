public import CmuxNextDesign

/// `appearance.backgroundOpacity` (0...1, the window's opacity), `appearance.backgroundBlur`
/// (`frosted`, `glass`, `glass-clear` or `none` for no blur) and `appearance.backgroundBlurRadius`
/// in cmux.json: cmux's own window background over Ghostty's `background-opacity` and
/// `background-blur`. Unset keys keep Ghostty's values, so a window stays
/// opaque until one of the two configs asks for translucency. `appearance.pictureOpacity` is how
/// strongly a background picture shows, apart from the window's opacity
/// (``SettingsController/migratePictureOpacity()`` split it from `backgroundOpacity`).
public nonisolated enum WindowBackgroundSetting {
    // The paths, the opacity range (as Ghostty's `background-opacity`) and the inactive dim's range
    // and default (0: a window looks the same in front and behind) are generated from
    // schemas/settings/source/appearance.json (SettingsSchema+Appearance*.generated.swift).

    /// The other window background key a write to `path` changes with it,
    /// so the pair is either Ghostty's or cmux's own: an opacity with
    /// Material unset (Ghostty) also names the material Ghostty's blur gives.
    /// Removing the opacity removes that material too (back to Ghostty), but
    /// keeps one the user chose; removing the material removes the opacity.
    ///
    /// - Parameter path: The key being written.
    /// - Parameter value: Its new value; nil removes it.
    /// - Parameter root: The settings document before the write.
    /// - Parameter ghosttyMaterial: The material the config files' own
    ///   `background-blur` gives: what leaving Ghostty names.
    /// - Returns: Extra edits for the same write; empty for any other key.
    public static func linkedEdits(writing path: [String], value: JSONValue?, in root: JSONValue,
                                   ghosttyMaterial: WindowMaterialChoice) -> [(path: [String], value: JSONValue?)] {
        switch path {
        case opacityPath where value != nil:
            guard root.value(at: materialPath) == nil else { return [] }
            return [(materialPath, .string(ghosttyMaterial.rawValue))]
        case opacityPath:
            return root.value(at: materialPath)?.stringValue == ghosttyMaterial.rawValue ? [(materialPath, nil)] : []
        case materialPath where value == nil:
            return root.value(at: opacityPath) == nil ? [] : [(opacityPath, nil)]
        default:
            return []
        }
    }

    /// The material a fresh install's window starts on (Leo, 2026-11-05: "new install should default
    /// to glass"). Existing installs keep what they have: only the first launch writes it.
    public static let freshInstallMaterial = WindowMaterialChoice.glass

    /// The edit a fresh install's first launch writes: Material Glass, unless cmux.json already names
    /// a window background or the Ghostty config's own `background-blur` gives a material.
    ///
    /// - Parameter root: The settings document before the write.
    /// - Parameter ghosttyMaterial: The material the config files' own `background-blur` gives.
    /// - Returns: The material write, or none.
    public static func freshInstallEdits(in root: JSONValue,
                                         ghosttyMaterial: WindowMaterialChoice) -> [(path: [String], value: JSONValue?)] {
        guard root.value(at: materialPath) == nil, root.value(at: opacityPath) == nil,
              ghosttyMaterial == .unblurred else { return [] }
        return [(materialPath, .string(freshInstallMaterial.rawValue))]
    }

    /// A missing key keeps Ghostty's value with no diagnostic; a bad value
    /// keeps it too, plus a diagnostic at the key.
    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> WindowBackgroundOverride {
        var opacity: Double?
        if let value = root.value(at: opacityPath) {
            if let number = value.doubleValue, opacityRange.contains(number) {
                opacity = number
            } else {
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "appearance.backgroundOpacity",
                                                      message: "expected a number from 0 to 1, such as 0.85"))
            }
        }
        var material: WindowMaterialChoice?
        if let value = root.value(at: materialPath) {
            if let text = value.stringValue, let choice = WindowMaterialChoice(rawValue: text) {
                material = choice
            } else {
                let choices = WindowMaterialChoice.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "appearance.backgroundBlur",
                                                      message: "expected one of \(choices)"))
            }
        }
        let (cellBackgrounds, cellDiagnostic) = TerminalCellBackgroundsSetting.parse(root)
        if let cellDiagnostic { diagnostics.append(cellDiagnostic) }
        var blurRadius: Int?
        if let value = root.value(at: blurRadiusPath) {
            if let number = value.doubleValue, blurRadiusRange.contains(number) {
                blurRadius = Int(number.rounded())
            } else {
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "appearance.backgroundBlurRadius",
                                                      message: "expected a number of points from 0 to 64, such as 20"))
            }
        }
        // Read where they apply (``pictureOpacity(in:)``, `BackgroundVideoPlaybackSetting.value(in:)`);
        // a bad value is reported here, with the window background it goes with.
        if root.value(at: pictureOpacityPath) != nil, pictureOpacity(in: root) == nil {
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "appearance.pictureOpacity",
                                                  message: "expected a number from 0 to 1, such as 0.4"))
        }
        if let diagnostic = BackgroundVideoPlaybackSetting.diagnostic(root) { diagnostics.append(diagnostic) }
        return WindowBackgroundOverride(opacity: opacity, material: material, cellBackgrounds: cellBackgrounds, blurRadius: blurRadius)
    }

    /// `appearance.pictureOpacity`: how strongly the picture shows over the theme color, apart
    /// from the window's opacity, 0...1. nil when missing (the theme's tint) or bad.
    public static func pictureOpacity(in root: JSONValue) -> Double? {
        guard let number = root.value(at: pictureOpacityPath)?.doubleValue, pictureOpacityRange.contains(number) else { return nil }
        return number
    }

    /// `appearance.inactiveWindowDim`; a missing key is the default (0), a bad value the default plus a diagnostic.
    static func parseInactiveDim(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Double {
        guard let value = root.value(at: inactiveDimPath) else { return inactiveDimDefault }
        guard let number = value.doubleValue, inactiveDimRange.contains(number) else {
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "appearance.inactiveWindowDim",
                                                  message: "expected a number from 0 to 1, such as 0.15"))
            return inactiveDimDefault
        }
        return number
    }
}
