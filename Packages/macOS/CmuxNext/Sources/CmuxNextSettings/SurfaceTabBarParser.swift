public import Foundation

/// Parses `ui.surfaceTabBar.buttons` (or the legacy root `surfaceTabBarButtons`) and cmux.json
/// `actions` through Rust (`layout.surface_tab_bar`, cmux-tui/crates/cmux-config/src/app_ops/layout/
/// actions.rs, with its tests): the entry forms, the built-in button IDs and the diagnostics live
/// there. A set list draws no buttons (TAB-STRIP-TRAILING-BUTTONS-REMOVED); its inline command
/// entries stay palette actions.
public struct SurfaceTabBarParser {
    public init() {}
    public struct Result: Sendable, Hashable {
        public var tabBar: SurfaceTabBarConfig
        /// Every command action: `actions.<name>` plus inline command buttons.
        public var actions: [ConfigCommandAction]
        public var diagnostics: [SettingsDiagnostic]
    }

    public nonisolated static func parse(_ root: JSONValue, configDirectory: URL) -> Result {
        let kept = root.keeping([["actions"], ["ui", "surfaceTabBar", "buttons"], ["surfaceTabBarButtons"]])
        let reply = SettingsRust.answer("layout.surface_tab_bar", [
            "root": kept, "configDirectory": .string(configDirectory.path(percentEncoded: false)),
            "home": .string(NSHomeDirectory()),
        ])
        let diagnostics = (reply["diagnostics"]?.arrayValue ?? []).compactMap(SettingsDiagnostic.init(layout:))
        var tabBar = SurfaceTabBarConfig.defaults
        if reply["tabBar"]?["usesDefaults"]?.boolValue == false {
            let buttons = reply["tabBar"]?["buttons"]?.arrayValue ?? []
            tabBar = SurfaceTabBarConfig(buttons: buttons.compactMap(ConfigActionParser.button), usesDefaults: false)
        }
        let actions = (reply["actions"]?.arrayValue ?? []).compactMap(ConfigActionParser.action)
        return Result(tabBar: tabBar, actions: actions, diagnostics: diagnostics)
    }
}
