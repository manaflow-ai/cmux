/// `window.settingsPresentation` in cmux-next.json: where Settings opens. `tab` (the default) is an
/// internal page tab in the active pane; `page` is the window's top page, the whole window with the
/// category sidebar on the left, as the reference desktop agent apps draw their settings (a look
/// turns it on: customize-app-profiles, the settings surface). `sidebar` (a prototype, #74454) is
/// that page with the app's own sidebar handed to Settings: the workspace list steps aside and the
/// Settings sections take its column, with Back to leave, as Capy draws its settings.
///
/// Read from the snapshot's document, not stored: only the literal `"page"` turns it on, so a
/// missing or unknown value keeps the tab.
public nonisolated struct SettingsPresentationSetting: Sendable {
    // `configPath`, `fallback` ("tab") and `values` are generated from schemas/settings/source/general.json.

    /// Makes the value from its parts.
    public init() {}

    /// Whether Settings opens as the window's top page in `root` (`page`, or `sidebar`, which is that page too).
    public func opensAsPage(in root: JSONValue) -> Bool {
        let value = root.value(at: Self.configPath)?.stringValue
        return value == "page" || value == "sidebar"
    }

    /// Whether Settings, shown as the window's top page, takes the app's sidebar column in `root` (`sidebar`).
    public func takesSidebar(in root: JSONValue) -> Bool {
        root.value(at: Self.configPath)?.stringValue == "sidebar"
    }
}
