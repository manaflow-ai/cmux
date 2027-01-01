public import CmuxNextActions

/// The person's right-click menu arrangements, in cmux.json (Settings > Menus):
///
/// ```jsonc
/// "contextMenus": {
///   "showCustomizeItem": true,
///   "layouts": {
///     "workspaceRow": {
///       "items": ["renameWorkspace", "workspace.copyPath", "-",
///                 {"key": "group:a1", "title": "Mine", "items": ["home.messageAbout", {"key": "folder:move", "items": []}]},
///                 {"key": "folder:more", "items": ["palette.markWorkspaceUnread"]}, "-", "closeWorkspace"],
///       "hidden": ["workspace.duplicate"]
///     }
///   }
/// }
/// ```
///
/// A menu without a layout is drawn as the app generates it (``ContextMenuLayout``). An unknown
/// menu or a malformed layout is dropped with a diagnostic; unknown row keys are dropped when the
/// layout is applied, so a row the app retired never breaks the menu. A row can be one of the person's
/// own `actions` (`cmuxConfig.<name>`): it is drawn while that action exists and never dropped, so the
/// order in which settings and those actions load does not matter.
public nonisolated struct ContextMenusSetting: Sendable, Hashable {
    public static let configPath = ["contextMenus"]
    public static let layoutsPath = configPath + ["layouts"]

    public var layouts: [ActionMenuContext: ContextMenuLayout] = [:]
    public var showsCustomizeItem = ContextMenusSetting.showCustomizeItemDefault

    public init(layouts: [ActionMenuContext: ContextMenuLayout] = [:], showsCustomizeItem: Bool = ContextMenusSetting.showCustomizeItemDefault) {
        self.layouts = layouts
        self.showsCustomizeItem = showsCustomizeItem
    }

    public static func read(_ root: JSONValue) -> ContextMenusSetting {
        var diagnostics: [SettingsDiagnostic] = []
        return parse(root, diagnostics: &diagnostics)
    }

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> ContextMenusSetting {
        let reply = answer(root.keeping([configPath]), contexts: ActionMenuContext.allCases.map(\.rawValue))
        diagnostics += (reply["diagnostics"]?.arrayValue ?? []).compactMap { item in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
        var setting = ContextMenusSetting(showsCustomizeItem: reply["showCustomizeItem"]?.boolValue ?? showCustomizeItemDefault)
        for (name, value) in reply["layouts"]?.objectValue ?? [:] {
            if let context = ActionMenuContext(rawValue: name), let layout = decoded(value) { setting.layouts[context] = layout }
        }
        return setting
    }

    /// Rust `fields.context_menus`: `showCustomizeItem`, the good `layouts` and the diagnostics.
    private static func answer(_ root: JSONValue, contexts: [String]) -> JSONValue {
        SettingsRust.answer("fields.context_menus", ["root": root, "contexts": .array(contexts.map(JSONValue.string))])
    }

    /// A layout object (cmux.json, or a Settings > Menus write): `items`, the menu as a tree (a row
    /// key, `-`, or `{"key", "title"?, "items"}` for a submenu), and `hidden` keys. The first
    /// shape, `top` (keys) and `more` (keys moved into More), still reads. Nil for anything else,
    /// past 8 levels of submenus or past 2,000 entries (Rust `fields.context_menus` reads it).
    public static func layout(_ value: JSONValue) -> ContextMenuLayout? {
        let reply = answer(["contextMenus": ["layouts": ["menu": value]]], contexts: ["menu"])
        return reply["layouts"]?["menu"].flatMap(decoded)
    }

    /// A layout as Rust answers it: `{items, hidden}` in the `items` shape.
    private static func decoded(_ value: JSONValue) -> ContextMenuLayout? {
        func node(_ item: JSONValue) -> ContextMenuLayout.Node? {
            if let key = item.stringValue { return key == ContextMenuLayout.separator ? .separator : .item(key) }
            guard let key = item["key"]?.stringValue, let items = item["items"]?.arrayValue else { return nil }
            return .folder(key: key, title: item["title"]?.stringValue, items: items.compactMap(node))
        }
        guard let items = value["items"]?.arrayValue else { return nil }
        return ContextMenuLayout(items: items.compactMap(node), hidden: (value["hidden"]?.arrayValue ?? []).compactMap(\.stringValue))
    }

    /// The value to write for `layout`.
    public static func value(_ layout: ContextMenuLayout) -> JSONValue {
        var members: [String: JSONValue] = ["items": .array(layout.items.map(nodeValue))]
        if !layout.hidden.isEmpty { members["hidden"] = .array(layout.hidden.map(JSONValue.string)) }
        return .object(members)
    }

    /// One tree entry as cmux.json holds it.
    public static func nodeValue(_ node: ContextMenuLayout.Node) -> JSONValue {
        switch node {
        case .separator: .string(ContextMenuLayout.separator)
        case .item(let key): .string(key)
        case .folder(let key, let title, let items):
            .object(["key": .string(key), "items": .array(items.map(nodeValue))].merging(title.map { ["title": .string($0)] } ?? [:]) { $1 })
        }
    }
}

extension SettingsController {
    /// Saves the person's arrangement of `context`'s menu; nil (Reset) removes it, so the menu
    /// follows the app's generated one again. Settings > Menus calls this on the person's gesture only.
    public func setContextMenuLayout(_ layout: ContextMenuLayout?, for context: ActionMenuContext) async throws {
        let path = ContextMenusSetting.layoutsPath + [context.rawValue]
        guard let layout else { return try await removePruning(path) }
        try await set(ContextMenusSetting.value(layout), at: path)
    }

    /// Whether whole right-click menus end with Customize Menu…; the default (off, Lawrence
    /// 2026-11-20: "drastically simplify all parts of the UI") removes the key.
    public func setShowsCustomizeMenuItem(_ show: Bool) async throws {
        if show == ContextMenusSetting.showCustomizeItemDefault { return try await removePruning(ContextMenusSetting.showCustomizeItemPath) }
        try await set(.bool(show), at: ContextMenusSetting.showCustomizeItemPath)
    }
}
