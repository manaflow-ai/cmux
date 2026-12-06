/// `browser.links` in cmux.json: what modified link clicks do in browser
/// tabs of both engines. Chrome's defaults: Command-click and middle click
/// open a background tab right after the page, Shift-Command-click a selected
/// one (user 2026-12-01: "we need to match chrome's behavior"; from
/// 2026-10-20 to then Command-click defaulted to `linkPlacement`, where
/// `layout.linkPlacement` puts every link, which is still a choice):
///
/// ```jsonc
/// "browser": {
///   "links": {
///     "cmdClick": "backgroundTab",
///     "cmdShiftClick": "foregroundTab",
///     "shiftClick": "splitRight",
///     "optionClick": "download",
///     "middleClick": "backgroundTab"
///   }
/// }
/// ```
///
/// Shift-click opens the link in the split right of the page (Lawrence
/// 2026-12-06: "hold shift click should just open in split to right"), as a
/// terminal's or a chat's Shift-click does; Chrome's `newWindow` stays a choice.
/// A plain click always loads the link in the current tab. A Shift-middle
/// click follows `cmdShiftClick`, as in Chrome. Each key's path and default come from
/// schemas/settings/source/browser.json (SettingsSchema+Browser.generated.swift).
public nonisolated struct BrowserLinkClickSetting: Sendable, Hashable {
    public typealias Action = BrowserLinkClickAction

    public var cmdClick = BrowserLinkClickSetting.cmdClickDefault
    public var cmdShiftClick = BrowserLinkClickSetting.cmdShiftClickDefault
    public var shiftClick = BrowserLinkClickSetting.shiftClickDefault
    public var optionClick = BrowserLinkClickSetting.optionClickDefault
    public var middleClick = BrowserLinkClickSetting.middleClickDefault

    public init() {}

    public static let fallback = BrowserLinkClickSetting()
    public static let configPath = ["browser", "links"]

    /// Each key under `browser.links`, with its field.
    public static var keys: [(name: String, field: WritableKeyPath<BrowserLinkClickSetting, Action>)] { [
        ("cmdClick", \.cmdClick), ("cmdShiftClick", \.cmdShiftClick), ("shiftClick", \.shiftClick),
        ("optionClick", \.optionClick), ("middleClick", \.middleClick),
    ] }

    /// Missing keys are defaults with no diagnostic; a bad value is that
    /// key's default plus a diagnostic (Rust `link_rules.clicks`).
    static func parse(_ root: JSONValue) -> (BrowserLinkClickSetting, [SettingsDiagnostic]) {
        let reply = SettingsRust.answer("link_rules.clicks", ["root": root.keeping([configPath])])
        var setting = fallback
        for (name, field) in keys {
            if let action = reply["clicks"]?[name]?.stringValue.flatMap(Action.init(rawValue:)) { setting[keyPath: field] = action }
        }
        let diagnostics = (reply["problems"]?.arrayValue ?? []).compactMap { item -> SettingsDiagnostic? in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
        return (setting, diagnostics)
    }
}

/// What one modified link click does (`browser.links.*`).
public nonisolated enum BrowserLinkClickAction: String, Sendable, Hashable, CaseIterable {
    case currentTab
    case backgroundTab
    case foregroundTab
    /// Where `layout.linkPlacement` puts every link (default: the pane
    /// right of the page's pane, or a new split there).
    case linkPlacement
    /// The split right of the page's pane, whatever `layout.linkPlacement` says
    /// (Shift-click's default since 2026-12-06).
    case splitRight
    case newWindow
    case download
}
