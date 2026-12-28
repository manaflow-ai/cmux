public import CmuxNextCompat
public import CmuxNextPageContract

public typealias BrowserHibernationSetting = CmuxNextCompat.BrowserHibernationSetting

public nonisolated extension BrowserHibernationSetting {
    /// The value written to `browser.hibernation`.
    var configValue: JSONValue {
        switch mode {
        case .off: .string("off")
        case .moderate: .string("moderate")
        case .aggressive: .string("aggressive")
        case .minutes(let minutes): .number(minutes)
        }
    }

    /// The setting with `host` added to the exclusions ("Never Hibernate This Site"), lowercased;
    /// unchanged when an exclusion already matches it or there is no host (Rust
    /// `browser.hibernation_add_exclusion`, cmux-config app_ops/section_reads.rs).
    func addingExclusion(host: String?) -> BrowserHibernationSetting {
        let reply = SettingsRust.answer("browser.hibernation_add_exclusion",
                                        ["exclusions": .array(exclusions.map(JSONValue.string)), "host": host.map(JSONValue.string) ?? .null])
        guard let list = reply["exclusions"]?.arrayValue else { return self }
        var setting = self
        setting.exclusions = list.compactMap(\.stringValue)
        return setting
    }

    /// Parses the `browser` section (Rust `browser.hibernation`, cmux-config app_ops/section_reads.rs).
    /// Missing keys are defaults with no diagnostic; bad values are defaults plus a diagnostic.
    internal static func parse(_ root: JSONValue) -> (BrowserHibernationSetting, [SettingsDiagnostic]) {
        let reply = SettingsRust.answer("browser.hibernation", ["root": root])
        let diagnostics = (reply["diagnostics"]?.arrayValue ?? []).compactMap { item -> SettingsDiagnostic? in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
        var setting = fallback
        switch reply["mode"]?.stringValue {
        case "off": setting.mode = .off
        case "aggressive": setting.mode = .aggressive
        case "minutes": setting.mode = .minutes(reply["hidden_minutes"]?.doubleValue ?? 30)
        default: setting.mode = .moderate
        }
        if let list = reply["exclusions"]?.arrayValue { setting.exclusions = list.compactMap(\.stringValue) }
        setting.includesPinnedTabs = reply["includes_pinned_tabs"]?.boolValue ?? setting.includesPinnedTabs
        if let freeze = reply["freeze_seconds"] { setting.freezeSeconds = freeze.doubleValue }
        setting.neighborRadius = reply["neighbor_radius"]?.doubleValue.flatMap { Int(exactly: $0) } ?? setting.neighborRadius
        setting.discardsAutomatically = reply["discards_automatically"]?.boolValue ?? false
        setting.wakesOnHover = reply["wakes_on_hover"]?.boolValue ?? setting.wakesOnHover
        return (setting, diagnostics)
    }
}
