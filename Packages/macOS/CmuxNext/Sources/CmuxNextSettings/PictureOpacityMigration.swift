public import Foundation

/// Splits the window's opacity from the picture's in a settings file written before they were apart
/// (Lawrence, 2026-12-06: "separate settings for window transparency vs background image/video
/// transparency"). Until then `appearance.backgroundOpacity` over a background picture was the theme
/// color laid over the picture, and the picture covered the desktop at any value. Over a picture that
/// value becomes Picture Opacity (`appearance.pictureOpacity`, `1 - opacity`) and the window
/// opacity goes, so the window looks as it did; it never ran under the new meaning.
///
/// Once per Mac (`marker`); a file with no picture, with Picture Opacity already set or with no
/// opacity keeps its keys.
///
/// ```swift
/// PictureOpacityMigration.edits(in: ["appearance": ["background": "monet", "backgroundOpacity": 0.7]])
/// // [(["appearance", "pictureOpacity"], 0.3), (["appearance", "backgroundOpacity"], nil)]
/// ```
public nonisolated enum PictureOpacityMigration {
    /// The `marker` key set once the migration ran.
    public static let doneKey = "settings.migration.pictureOpacity"

    /// The edits that move `root`'s picture tint to Picture Opacity; empty when nothing moves.
    public static func edits(in root: JSONValue) -> [(path: [String], value: JSONValue?)] {
        guard let opacity = root.value(at: WindowBackgroundSetting.opacityPath)?.doubleValue,
              WindowBackgroundSetting.opacityRange.contains(opacity),
              root.value(at: WindowBackgroundSetting.pictureOpacityPath) == nil, showsPicture(root) else { return [] }
        let picture = ((1 - opacity) * 100).rounded() / 100
        return [(WindowBackgroundSetting.pictureOpacityPath, .number(picture)), (WindowBackgroundSetting.opacityPath, nil)]
    }

    /// Whether `root` names a background picture anywhere the window's opacity tinted it: the
    /// app's, its light or dark side, a display's, or the older bundled art.
    static func showsPicture(_ root: JSONValue) -> Bool {
        let picked = { (path: [String]) in root.value(at: path)?.stringValue.map { !$0.isEmpty && $0 != "none" } ?? false }
        if [BackdropSelectionSetting.configPath, BackdropSelectionSetting.lightPath, BackdropSelectionSetting.darkPath,
            BackdropArtSetting.configPath].contains(where: picked) { return true }
        guard case .object(let displays)? = root.value(at: BackdropSelectionSetting.displayBackgroundsPath) else { return false }
        return displays.values.contains { $0.stringValue.map { !$0.isEmpty && $0 != "none" } ?? false }
    }

    /// Rewrites `file` once per Mac (`marker`); returns whether it wrote.
    @discardableResult @MainActor
    public static func run(file: CmuxConfigFile, marker: UserDefaults) async throws -> Bool {
        guard !marker.bool(forKey: doneKey) else { return false }
        let edits = edits(in: try await file.document())
        for edit in edits {
            if let value = edit.value { try await file.set(value, at: edit.path) } else { try await file.remove(edit.path) }
        }
        marker.set(true, forKey: doneKey)
        return !edits.isEmpty
    }
}
