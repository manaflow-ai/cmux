public import CmuxNextDesign

/// `appearance.backgroundVideoPlayback` in cmux.json: when a video background plays
/// (``BackgroundVideoPlayback``): `visible` (the default), `focused` or `paused`. Whatever it says,
/// a video rests while no one can see it, in Low Power Mode, when the Mac runs hot and under
/// Reduce Motion (`BackdropVideoView`).
public nonisolated enum BackgroundVideoPlaybackSetting {
    /// The choice in `root`: the default when missing or bad.
    public static func value(in root: JSONValue) -> BackgroundVideoPlayback {
        root.value(at: configPath)?.stringValue.flatMap(BackgroundVideoPlayback.init(rawValue:)) ?? fallback
    }

    /// The diagnostic for a bad value; nil when it is missing or good.
    static func diagnostic(_ root: JSONValue) -> SettingsDiagnostic? {
        guard let value = root.value(at: configPath),
              value.stringValue.flatMap(BackgroundVideoPlayback.init(rawValue:)) == nil else { return nil }
        let choices = BackgroundVideoPlayback.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
        return SettingsDiagnostic(kind: .invalidValue, path: "appearance.backgroundVideoPlayback", message: "expected one of \(choices)")
    }
}
