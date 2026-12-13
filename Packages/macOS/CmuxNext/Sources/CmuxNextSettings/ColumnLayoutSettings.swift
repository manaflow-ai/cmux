public import CmuxNextDesign
public import CoreGraphics

/// Column and split defaults in cmux.json (plans/cmux-next/column-sizing.md):
/// `layout.splitSizing`, `layout.newColumnWidth`, `layout.dockColumnEdge`,
/// `layout.dockColumnMode`, `layout.frameOrientation`, `layout.minimumPaneWidth`,
/// `layout.minimumPaneHeight`, `layout.rows`, `layout.focusFollowsMouse`, `layout.fadeInactivePanes`, `layout.scrollAreas`,
/// `layout.scrollModifier`, `layout.pagesHandleCommandScroll`. A missing key is the default with no
/// diagnostic; a bad value is the default plus a diagnostic.
public nonisolated enum ColumnLayoutSettings {
    static func choice<T: RawRepresentable & CaseIterable>(_ root: JSONValue, _ path: [String], fallback: T,
                                                           diagnostics: inout [SettingsDiagnostic]) -> T where T.RawValue == String {
        guard let value = root.value(at: path) else { return fallback }
        guard let text = value.stringValue, let parsed = T(rawValue: text) else {
            let choices = T.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: path.joined(separator: "."), message: "expected one of \(choices)"))
            return fallback
        }
        return parsed
    }

    /// `path`, or `legacy` when only the old key is set (R87).
    static func path(_ root: JSONValue, _ path: [String], legacy: [String]) -> [String] {
        root.value(at: path) == nil && root.value(at: legacy) != nil ? legacy : path
    }

    /// Parses every key into `snapshot` (Rust `fields.column_layout`; `layout.fadeInactivePanes` here).
    static func parse(_ root: JSONValue, into snapshot: inout CmuxConfigSnapshot) {
        var diagnostics: [SettingsDiagnostic] = []
        let reply = SettingsRust.answer("fields.column_layout", ["root": root.keeping([["layout"]])])
        let values = reply["values"] ?? .object([:])
        func raw<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
            values[key]?.stringValue.flatMap(T.init(rawValue:)) ?? fallback
        }
        snapshot.splitSizing = raw("splitSizing", splitSizingDefault)
        snapshot.newColumnWidth = values["newColumnWidth"]?["mode"]?.stringValue.flatMap(NewColumnWidthMode.init(rawValue:)) ?? newColumnWidthDefault
        if let fixed = values["newColumnWidth"]?["fixed"]?.doubleValue { snapshot.defaultColumnWidth = fixed }
        snapshot.dockColumnEdge = raw("dockColumnEdge", dockEdgeDefault)
        snapshot.dockColumnMode = raw("dockColumnMode", dockModeDefault)
        snapshot.frameOrientation = raw("frameOrientation", frameOrientationDefault)
        snapshot.layoutScrollModifier = raw("scrollModifier", scrollModifierDefault)
        snapshot.minimumPaneContentSize = CGSize(width: values["minimumPaneWidth"]?.doubleValue ?? minimumPaneWidthDefault,
                                                 height: values["minimumPaneHeight"]?.doubleValue ?? minimumPaneHeightDefault)
        snapshot.layoutRows = values["rows"]?.boolValue ?? rowsDefault
        snapshot.focusFollowsMouse = values["focusFollowsMouse"]?.boolValue ?? focusFollowsMouseDefault
        snapshot.layoutScrollAreas = values["scrollAreas"]?.boolValue ?? scrollAreasDefault
        snapshot.pagesHandleCommandScroll = values["pagesHandleCommandScroll"]?.boolValue ?? pagesHandleCommandScrollDefault
        diagnostics += (reply["diagnostics"]?.arrayValue ?? []).compactMap { item in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
        let fade = root.value(at: fadeInactivePanesPath)
        snapshot.fadeInactivePanes = fade?.boolValue ?? fadeInactivePanesDefault
        if let fade, fade.boolValue == nil {
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "layout.fadeInactivePanes", message: "expected true or false"))
        }
        snapshot.diagnostics += diagnostics
    }
}
