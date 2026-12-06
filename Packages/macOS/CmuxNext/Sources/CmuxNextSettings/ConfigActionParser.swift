public import Foundation

/// Decodes the `layout.surface_tab_bar` reply's actions, buttons and icons (``SurfaceTabBarParser``);
/// the parse of cmux.json `actions` is Rust's (cmux-config `app_ops/layout/actions.rs`).
enum ConfigActionParser {
    /// `{name, title, tooltip?, icon?, command, target}` as a command action.
    nonisolated static func action(_ value: JSONValue) -> ConfigCommandAction? {
        guard let name = value["name"]?.stringValue, let title = value["title"]?.stringValue,
              let command = value["command"]?.stringValue else { return nil }
        return ConfigCommandAction(
            name: name, title: title, tooltip: value["tooltip"]?.stringValue, icon: icon(value["icon"]),
            command: command,
            target: value["target"]?.stringValue.flatMap(ConfigCommandAction.Target.init(rawValue:)) ?? .newTabInCurrentPane
        )
    }

    /// `{id, actionID, title?, tooltip?, icon?}` as a tab bar button.
    nonisolated static func button(_ value: JSONValue) -> TabBarButtonSpec? {
        guard let id = value["id"]?.stringValue, let actionID = value["actionID"]?.stringValue else { return nil }
        return TabBarButtonSpec(id: id, actionID: actionID, title: value["title"]?.stringValue,
                                tooltip: value["tooltip"]?.stringValue, icon: icon(value["icon"]))
    }

    /// `{symbol: name}` or `{image: absolute path}`.
    nonisolated static func icon(_ value: JSONValue?) -> ConfigIcon? {
        if let symbol = value?["symbol"]?.stringValue { return .symbol(symbol) }
        if let path = value?["image"]?.stringValue { return .image(URL(filePath: path).standardizedFileURL) }
        return nil
    }
}
