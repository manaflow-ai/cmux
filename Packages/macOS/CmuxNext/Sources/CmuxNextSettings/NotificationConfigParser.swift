public import CmuxNextDesign

/// `notifications.*` and `feed.mirrorNotifications` in cmux.json (the attention ring is
/// `PaneRingConfigParser.attention`), read by Rust (`notifications.parse`). A bad value keeps its
/// default with a diagnostic.
enum NotificationConfigParser {
    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> NotificationPreferences {
        let reply = SettingsRust.answer("notifications.parse", ["root": root.keeping([["notifications"], ["feed"]])])
        diagnostics += (reply["diagnostics"]?.arrayValue ?? []).compactMap { item in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
<<<<<<< Updated upstream
        var prefs = SettingsRust.decode(reply["prefs"], as: NotificationPreferences.self) ?? NotificationPreferences()
        for (source, entry) in reply["prefs"]?["sources"]?.objectValue ?? [:] {
            guard let source = NotificationSource(rawValue: source) else { continue }
            prefs.sources[source]?.color = entry["color"]?.stringValue.flatMap(ThemeRGB.init(cssHex:))
=======
        if let value = reader.bool("dockBadge") { prefs.dockBadge = value }
        if let value = reader.choice("dockBounce", DockBounceMode.self) { prefs.dockBounce = value }
        if let value = reader.choice("showPreviews", NotificationPreviews.self) { prefs.showPreviews = value }
        diagnostics += reader.diagnostics
        if var toast = ConfigFieldReader(root, at: ["notifications", "toast"], diagnostics: &diagnostics) {
            if let value = toast.choice("style", CmuxToastStyle.self) { prefs.toastStyle = value }
            diagnostics += toast.diagnostics
        }
        prefs.quietHours = quietHours(root, diagnostics: &diagnostics)
        prefs.mutedWorkspaces = mutedWorkspaces(root, diagnostics: &diagnostics)
        prefs.sounds = sounds(root, diagnostics: &diagnostics)
        for source in NotificationSource.allCases {
            guard var entry = ConfigFieldReader(root, at: ["notifications", "sources", source.rawValue], diagnostics: &diagnostics) else { continue }
            var overrides = NotificationSourceOverrides()
            overrides.dismissal = entry.choice("dismissal", NotificationDismissal.self)
            overrides.color = entry.color("color") ?? nil
            overrides.sound = entry.string("sound")
            overrides.desktop = entry.bool("desktop")
            diagnostics += entry.diagnostics
            prefs.sources[source] = overrides
>>>>>>> Stashed changes
        }
        return prefs
    }
}
