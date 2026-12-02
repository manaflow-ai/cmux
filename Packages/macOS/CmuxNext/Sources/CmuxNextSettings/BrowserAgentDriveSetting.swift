/// `browser.agents.driveIndicator` in cmux.json: what a browser pane shows while an agent drives it
/// (RFD 0125 D7.5): the D1 ring on the profile button, a 2 pt pane border in the agent's color and a
/// Stop control, or one of the gallery variants. Off unless set (UI hold). `configPath`, `fallback` and
/// `BrowserAgentDriveIndicator` come from schemas/settings/source/browser.json.
public nonisolated struct BrowserAgentDriveSetting: Sendable {
    public init() {}

    /// Absent is off; a value that is not one of the choices is off plus a diagnostic.
    public static func parse(_ root: JSONValue) -> (BrowserAgentDriveIndicator, SettingsDiagnostic?) {
        guard let value = root.value(at: configPath) else { return (fallback, nil) }
        guard let text = value.stringValue, let style = BrowserAgentDriveIndicator(rawValue: text) else {
            let choices = BrowserAgentDriveIndicator.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: " or ")
            return (fallback, SettingsDiagnostic(kind: .invalidValue, path: "browser.agents.driveIndicator", message: "expected \(choices)"))
        }
        return (style, nil)
    }

    /// The value in `snapshot` (read from its root, so CmuxConfigSnapshot, at its size budget, keeps no
    /// field for it); a bad value reads as off, and the schema row's validation reports it.
    public static func value(in snapshot: CmuxConfigSnapshot) -> BrowserAgentDriveIndicator { parse(snapshot.root).0 }
}
