import CmuxNextCompat
public import Foundation

/// The classic keys already imported into one settings file, kept beside it (`cmux-next.json.classic-imported.json`).
/// Stable, RC and NIGHTLY share the file but not their UserDefaults: with only each channel's own markers, the first
/// launch of a second channel brought back every classic value the person had since removed.
nonisolated struct ClassicImportRecord: Sendable, Equatable {
    /// One classic source, each imported on its own.
    nonisolated enum Part: String, CaseIterable, Sendable {
        /// Classic's `cmux.json`, by the key it had there.
        case config
        /// Classic's Settings window, by the next key (`classicPreferencesImported`'s list).
        case preferences
        /// Shortcuts recorded in classic, as `shortcuts.bindings.<action id>`.
        case shortcuts
    }

    static let suffix = "classic-imported.json"
    /// Set in the defaults of the channel that started the record: classic's upgrade defaults are that channel's to apply.
    static let ownerKey = "classicImportRecordOwner.1"

    /// Dotted keys by part; a part no channel imported yet is absent.
    var keys: [Part: Set<String>] = [:]

    init(_ keys: [Part: Set<String>] = [:]) { self.keys = keys }

    /// Reads ``text``; nil when it is not a record.
    init?(text: String) {
        guard case .object(let root)? = try? JSONC.parse(text) else { return nil }
        for part in Part.allCases {
            if let list = root[part.rawValue]?.arrayValue { keys[part] = Set(list.compactMap(\.stringValue)) }
        }
    }

    var text: String {
        var root: [String: JSONValue] = [
            "note": .string("Classic cmux settings already imported into this file. cmux does not import them again, so one you remove stays removed."),
        ]
        for (part, keys) in keys { root[part.rawValue] = .array(keys.sorted().map(JSONValue.string)) }
        return JSONValue.object(root).prettyText() + "\n"
    }

    mutating func add(_ added: [Part: Set<String>]) { keys.merge(added) { $0.union($1) } }

    /// The keys `value` at `path` holds. Three levels deep is one key (`shortcuts.bindings.<id>`,
    /// `agents.harnesses.<name>`): part of a binding or a harness is never imported alone. An empty object holds none.
    static func leaves(_ value: JSONValue, at path: [String] = []) -> Set<String> {
        guard path.count < 3, case .object(let members) = value else { return [path.joined(separator: ".")] }
        return members.reduce(into: []) { $0.formUnion(leaves($1.value, at: path + [$1.key])) }
    }

    /// `value` at `path` without the keys `part` holds: whole when it holds none of them.
    func pending(_ value: JSONValue, at path: [String], in part: Part) -> [(path: [String], value: JSONValue)] {
        let done = keys[part] ?? []
        if (1...path.count).contains(where: { done.contains(path.prefix($0).joined(separator: ".")) }) { return [] }
        guard case .object(let members) = value, !done.isDisjoint(with: Self.leaves(value, at: path)) else { return [(path, value)] }
        return members.flatMap { pending($0.value, at: path + [$0.key], in: part) }
    }
}

extension CmuxConfigFile {
    /// The record beside the file, or nil when no channel left one.
    func classicImportRecord() -> ClassicImportRecord? {
        readBeside(suffix: ClassicImportRecord.suffix).flatMap(ClassicImportRecord.init(text:))
    }

    /// Adds `keys` to the record on disk now, so another channel's keys stay.
    @discardableResult
    func recordClassicImport(_ keys: [ClassicImportRecord.Part: Set<String>]) throws -> ClassicImportRecord {
        let before = classicImportRecord()
        var record = before ?? ClassicImportRecord()
        record.add(keys)
        if record != before { try writeBeside(suffix: ClassicImportRecord.suffix, text: record.text) }
        return record
    }
}

extension SettingsController {
    /// The preferences of the other channels that share this build's settings file, stable first. A DEV build has its
    /// own file and never derives settings from another build's preferences (`BuildStatePaths`): none.
    public static func otherClassicChannels(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> [UserDefaults] {
        BuildIdentity(bundleID: bundleIdentifier, bundledTag: nil).isolatesSharedState ? []
            : ClassicShortcutImport.domains.filter { $0 != bundleIdentifier }.compactMap { UserDefaults(suiteName: $0) }
    }

    /// The file's record, first completed from the markers of `channels` (this channel's `marker` and any other): an
    /// import made before the record existed left only those. Which keys such an import brought is read from classic as
    /// it is now. Nil when no channel imported anything.
    @discardableResult
    func classicImportRecord(marker: UserDefaults, otherChannels: [UserDefaults] = [], classicURL: URL? = nil) async throws -> ClassicImportRecord? {
        let channels = [marker] + otherChannels
        let record = await file.classicImportRecord()
        var found: [ClassicImportRecord.Part: Set<String>] = [:]
        if record?.keys[.config] == nil, channels.contains(where: { $0.bool(forKey: Self.classicConfigImportedKey) }) {
            // Classic's file may be broken now: the config import reports that itself.
            found[.config] = try? await file.classicSettingKeys(from: classicURL ?? CmuxConfigFile.classicURL())
        }
        let preferences = Set(channels.flatMap { $0.stringArray(forKey: ClassicPreferenceImport.importedKey) ?? [] })
        if !preferences.isSubset(of: record?.keys[.preferences] ?? []) { found[.preferences] = preferences }
        if record?.keys[.shortcuts] == nil, channels.contains(where: { $0.bool(forKey: ClassicShortcutImport.importedKey) }) {
            found[.shortcuts] = Set(classicShortcuts(in: channels).flatMap(\.keys))
        }
        guard !found.isEmpty || (record == nil && channels.contains { Self.hasClassicMarker($0) }) else { return record }
        return try await recordClassicImport(found, marker: marker, owns: Self.hasClassicMarker(marker))
    }

    /// Records imported `keys` beside the file; the channel that starts the record `owns` it.
    @discardableResult
    func recordClassicImport(_ keys: [ClassicImportRecord.Part: Set<String>], marker: UserDefaults, owns: Bool = true) async throws -> ClassicImportRecord {
        if owns, await file.classicImportRecord() == nil { marker.set(true, forKey: ClassicImportRecord.ownerKey) }
        return try await file.recordClassicImport(keys)
    }

    /// Writes a classic import's `edits` where the file holds no value. Returns whether it wrote. A write can land and
    /// still throw (the daemon's answer is lost when its connection drops), which leaves values and no marker: the keys
    /// that landed are recorded before the error goes on, so the retry never writes one the person removed meanwhile.
    func writeClassicImport(_ edits: [(path: [String], value: JSONValue)], as part: ClassicImportRecord.Part, marker: UserDefaults) async throws -> Bool {
        guard !edits.isEmpty else { return false }
        do {
            let applied = try await file.setUnset(edits)
            if !applied.isEmpty { await reloadAfterWrite() }
            return !applied.isEmpty
        } catch {
            if let root = try? await file.document() {
                let landed = edits.filter { root.value(at: $0.path) == $0.value }
                if !landed.isEmpty {
                    let keys = landed.reduce(into: Set<String>()) { $0.formUnion(ClassicImportRecord.leaves($1.value, at: $1.path)) }
                    _ = try? await recordClassicImport([part: keys], marker: marker)
                }
            }
            throw error
        }
    }

    /// Whether `channel` ran any part of a classic import or upgrade.
    private static func hasClassicMarker(_ channel: UserDefaults) -> Bool {
        [classicConfigImportedKey, ClassicShortcutImport.importedKey, ClassicUpgradeDefaults.terminalAppliedKey].contains { channel.bool(forKey: $0) }
            || channel.stringArray(forKey: ClassicPreferenceImport.importedKey) != nil
    }
}
