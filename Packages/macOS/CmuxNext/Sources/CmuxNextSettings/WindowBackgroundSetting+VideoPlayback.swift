public import CmuxNextDesign

/// `appearance.backgroundVideoPlayback` in cmux.json: when a video background plays
/// (``BackgroundVideoPlayback``): `visible` (the default), `focused` or `paused`. Whatever it says,
/// a video rests while no one can see it, in Low Power Mode, when the Mac runs hot and under
/// Reduce Motion (`BackdropVideoView`).
public extension WindowBackgroundSetting {
    /// The Play Video Backgrounds choice in `root`: the default when missing or bad.
    static func videoPlayback(in root: JSONValue) -> BackgroundVideoPlayback {
        root.value(at: backgroundVideoPlaybackPath)?.stringValue.flatMap(BackgroundVideoPlayback.init(rawValue:)) ?? backgroundVideoPlaybackDefault
    }

    /// The diagnostic for a bad Play Video Backgrounds value; nil when it is missing or good.
    internal static func videoPlaybackDiagnostic(_ root: JSONValue) -> SettingsDiagnostic? {
        guard let value = root.value(at: backgroundVideoPlaybackPath),
              value.stringValue.flatMap(BackgroundVideoPlayback.init(rawValue:)) == nil else { return nil }
        let choices = BackgroundVideoPlayback.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
        return SettingsDiagnostic(kind: .invalidValue, path: "appearance.backgroundVideoPlayback", message: "expected one of \(choices)")
    }
}
