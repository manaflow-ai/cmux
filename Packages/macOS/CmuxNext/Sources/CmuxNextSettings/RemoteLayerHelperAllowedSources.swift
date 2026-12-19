/// Which code-signing sources may run as remote layer helpers.
public nonisolated enum RemoteLayerHelperAllowedSources: String, Sendable, Hashable, CaseIterable {
    /// Keep the approval and Preview flow used before helper source enforcement.
    case any
    /// Require a Developer ID signature and sealed code before a helper starts.
    case developerID
}

/// Resolve the choice in the Mac host as well as the daemon. The linked settings library's
/// embedded catalog can predate this row.
public nonisolated struct HelpersAllowedSourcesSetting {
    public nonisolated init() {}
    public static func read(_ root: JSONValue) -> RemoteLayerHelperAllowedSources {
        choice(root.value(at: allowedSourcesPath)) ?? allowedSourcesDefault
    }

    static func diagnostic(_ root: JSONValue) -> SettingsDiagnostic? {
        guard let value = root.value(at: allowedSourcesPath), choice(value) == nil else { return nil }
        let choices = RemoteLayerHelperAllowedSources.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
        return SettingsDiagnostic(kind: .invalidValue, path: allowedSourcesPath.joined(separator: "."), message: "expected one of \(choices)")
    }

    /// Feed the generic managed merge the setting path so the value and the lock travel together.
    static func applyingPolicy(_ forced: [String: JSONValue]) -> [String: JSONValue] {
        guard let allowed = choice(forced["HelpersAllowedSources"]) else { return forced }
        var layer = forced
        layer[allowedSourcesPath.joined(separator: ".")] = .string(allowed.rawValue)
        return layer
    }

    private static func choice(_ value: JSONValue?) -> RemoteLayerHelperAllowedSources? {
        value?.stringValue.flatMap(RemoteLayerHelperAllowedSources.init(rawValue:))
    }
}
