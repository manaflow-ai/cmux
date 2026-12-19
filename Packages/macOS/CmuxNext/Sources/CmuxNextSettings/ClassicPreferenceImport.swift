import CmuxNextCompat
public import Foundation

/// Classic cmux settings its Settings window kept only in its preferences
/// (UserDefaults), never in `cmux.json`, so adopting the classic file misses
/// them (hq#1870 parity audit). Next ships under classic's bundle IDs, so the
/// app's defaults are classic's preferences on the same channel.
///
/// Which keys are read and the next setting each lands on is Rust's table
/// (cmux-config `migrations/classic.rs`, `import.classic_preferences`); this
/// reads the domains and writes what Rust decides.
nonisolated enum ClassicPreferenceImport {
    /// The `cmux.json` paths already imported, so each is read once and a
    /// value the person later removes from `cmux.json` stays removed.
    static let importedKey = "classicPreferencesImported"

    /// The keys Rust reads from each domain, or nil when every one is imported.
    static func pendingKeys(done: [String]) throws -> [String]? {
        let reply = try SettingsRust.call("import.classic_preferences_pending", .object(["done": .array(done.map(JSONValue.string))]))
        guard reply["pending"]?.boolValue == true else { return nil }
        return (reply["keys"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    /// One domain's values for `keys`, as Rust reads them.
    static func source(_ defaults: UserDefaults, keys: [String]) -> JSONValue {
        var members: [String: JSONValue] = [:]
        for key in keys {
            if let value = defaults.object(forKey: key).flatMap(json) { members[key] = value }
        }
        return .object(members)
    }

    /// A preference value as JSON: a bool stays a bool, not the number NSNumber also is.
    static func json(_ value: Any) -> JSONValue? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber: .number(number.doubleValue)
        case let text as String: .string(text)
        case let items as [Any]: .array(items.compactMap(json))
        default: nil
        }
    }
}

extension SettingsController {
    /// `importClassicPreferences(from:marker:)` from classic's preferences:
    /// this channel's own (`marker`, the app's defaults) first, then the others.
    @discardableResult
    public func importClassicPreferences(marker: UserDefaults, bundleIdentifier: String? = Bundle.main.bundleIdentifier, retry: Bool = false)
        async throws -> Bool {
        let done = retry ? [] : marker.stringArray(forKey: ClassicPreferenceImport.importedKey) ?? []
        guard try ClassicPreferenceImport.pendingKeys(done: done) != nil else { return false }
        // A DEV build never derives its settings from another build's preferences (BuildStatePaths): its own only.
        let others = BuildIdentity(bundleID: bundleIdentifier, bundledTag: nil).isolatesSharedState ? []
            : ClassicShortcutImport.domains.filter { $0 != bundleIdentifier }.compactMap { UserDefaults(suiteName: $0) }
        return try await importClassicPreferences(from: [marker] + others, marker: marker, retry: retry)
    }

    /// Writes each classic preference Rust's table names to `cmux.json` from
    /// the first of `sources` that holds one, once per key (`marker` records
    /// it). A value `cmux.json` already has wins, and a value equal to next's
    /// default isn't written. Returns whether it wrote.
    @discardableResult
    public func importClassicPreferences(from sources: [UserDefaults], marker: UserDefaults, retry: Bool = false) async throws -> Bool {
        let done = retry ? [] : marker.stringArray(forKey: ClassicPreferenceImport.importedKey) ?? []
        guard let keys = try ClassicPreferenceImport.pendingKeys(done: done) else { return false }
        let root = try await file.value(at: []) ?? .object([:])
        let reply = try SettingsRust.call("import.classic_preferences", .object([
            "done": .array(done.map(JSONValue.string)),
            "file": root,
            "sources": .array(sources.map { ClassicPreferenceImport.source($0, keys: keys) }),
        ]))
        let edits: [(path: [String], value: JSONValue)] = (reply["edits"]?.arrayValue ?? []).compactMap { edit in
            guard let value = edit["value"] else { return nil }
            return ((edit["path"]?.arrayValue ?? []).compactMap(\.stringValue), value)
        }
        let applied = edits.isEmpty ? [] : try await file.setUnset(edits)
        if !applied.isEmpty { await reloadAfterWrite() }
        marker.set((reply["done"]?.arrayValue ?? []).compactMap(\.stringValue), forKey: ClassicPreferenceImport.importedKey)
        return !applied.isEmpty
    }
}
