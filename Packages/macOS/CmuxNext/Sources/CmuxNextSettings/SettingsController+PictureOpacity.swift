import Foundation

/// Splits the window's opacity from the picture's in a settings file written before they were apart
/// (Lawrence, 2026-12-06: "separate settings for window transparency vs background image/video
/// transparency"). Until then `appearance.backgroundOpacity` over a background picture was the theme
/// color laid over the picture, and the picture covered the desktop at any value. Over a picture that
/// value becomes Picture Opacity (`appearance.pictureOpacity`, `1 - opacity`). When the app's own
/// background is a picture the window opacity goes, so the window looks as it did; when only a light
/// or dark side or a display shows one, the value stays as the window's opacity where no picture shows.
///
/// Once per settings file (a record beside it, which every build reading the file sees); a file with
/// no picture, with Picture Opacity already set or with no opacity keeps its keys.
///
/// ```swift
/// SettingsController.pictureOpacityEdits(in: ["appearance": ["background": "monet", "backgroundOpacity": 0.7]])
/// // [(["appearance", "pictureOpacity"], 0.3), (["appearance", "backgroundOpacity"], nil)]
/// ```
extension SettingsController {
    /// The record the migration leaves beside the settings file once it ran (the edits it made).
    nonisolated static let pictureOpacityRecordSuffix = "picture-opacity-migrated.json"

    /// The edits that move `root`'s picture tint to Picture Opacity; empty when nothing moves.
    nonisolated static func pictureOpacityEdits(in root: JSONValue) -> [(path: [String], value: JSONValue?)] {
        guard let opacity = root.value(at: WindowBackgroundSetting.opacityPath)?.doubleValue,
              WindowBackgroundSetting.opacityRange.contains(opacity),
              root.value(at: WindowBackgroundSetting.pictureOpacityPath) == nil else { return [] }
        let picture: [(path: [String], value: JSONValue?)] = [(WindowBackgroundSetting.pictureOpacityPath, .number(((1 - opacity) * 100).rounded() / 100))]
        if [BackdropSelectionSetting.configPath, BackdropArtSetting.configPath].contains(where: { picked(root.value(at: $0)) }) {
            return picture + [(WindowBackgroundSetting.opacityPath, nil)]
        }
        return showsPictureSomewhere(root) ? picture : []
    }

    /// Whether a light or dark side or a display shows a picture (the app's own background does not).
    nonisolated static func showsPictureSomewhere(_ root: JSONValue) -> Bool {
        if [BackdropSelectionSetting.lightPath, BackdropSelectionSetting.darkPath].contains(where: { picked(root.value(at: $0)) }) { return true }
        guard case .object(let displays)? = root.value(at: BackdropSelectionSetting.displayBackgroundsPath) else { return false }
        return displays.values.contains(where: picked)
    }

    private nonisolated static func picked(_ value: JSONValue?) -> Bool { value?.stringValue.map { !$0.isEmpty && $0 != "none" } ?? false }

    /// Rewrites the settings file once (``pictureOpacityRecordSuffix``); returns whether it wrote.
    @discardableResult
    func migratePictureOpacity() async throws -> Bool {
        guard !(await file.hasRecordBeside(suffix: Self.pictureOpacityRecordSuffix)) else { return false }
        let edits = Self.pictureOpacityEdits(in: try await file.document())
        for edit in edits {
            if let value = edit.value { try await file.set(value, at: edit.path) } else { try await file.remove(edit.path) }
        }
        let record = JSONValue.object(Dictionary(uniqueKeysWithValues: edits.map { ($0.path.joined(separator: "."), $0.value ?? .null) }))
        try await file.writeBeside(suffix: Self.pictureOpacityRecordSuffix, text: record.prettyText() + "\n")
        return !edits.isEmpty
    }
}
