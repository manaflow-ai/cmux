/// `appearance.liquidGlass` in cmux.json: off by default (Lawrence, standup 2026-11-19), so web
/// pages draw the solid look Reduce Transparency draws: the opaque surface, no blur, a hairline rim
/// (`WebTheme.glass` is `off`). On, they draw their glass (the composer, Session Info, menus,
/// popovers, tooltips and hover cards). Native surfaces keep their own material.
public nonisolated struct LiquidGlassSetting {
    public nonisolated init() {}

    /// Settings > Appearance hides the Transparency row (#76331), so nobody can turn glass off
    /// there. While it is hidden, everyone draws Solid. The saved value stays in cmux.json and
    /// applies again when the row comes back: set this to false then.
    public static let isHidden = true

    /// What the app draws: Solid while the row is hidden, else the saved value.
    public static func effective(in snapshot: CmuxConfigSnapshot) -> Bool {
        isHidden ? false : snapshot.liquidGlass
    }

    /// A missing key is off with no diagnostic; a bad value is off plus a diagnostic.
    static func parse(_ root: JSONValue) -> (Bool, SettingsDiagnostic?) {
        guard let value = root.value(at: configPath) else { return (fallback, nil) }
        guard let enabled = value.boolValue else {
            return (fallback, SettingsDiagnostic(kind: .invalidValue, path: "appearance.liquidGlass",
                                                 message: "expected true or false"))
        }
        return (enabled, nil)
    }
}
