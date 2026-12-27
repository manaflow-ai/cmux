import CmuxNextActions
import CmuxNextCompat
public import Foundation

extension UserDefaults {
    /// Classic's preferences on the other channels, stable first. A DEV build has its own settings file and never
    /// derives settings from another build's preferences (`BuildStatePaths`): none.
    @MainActor static func otherClassicChannels(bundleIdentifier: String?) -> [UserDefaults] {
        BuildIdentity(bundleID: bundleIdentifier, bundledTag: nil).isolatesSharedState ? []
            : ClassicShortcutImport.domains.filter { $0 != bundleIdentifier }.compactMap { UserDefaults(suiteName: $0) }
    }

    /// Every channel that shares this build's settings file, itself (`own`) in its place: classic's domains in their
    /// order, then the apps only NEXT ships as. Whose import markers count, not where classic's settings are read.
    @MainActor public static func classicImportChannels(own: UserDefaults, bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> [UserDefaults] {
        guard !BuildIdentity(bundleID: bundleIdentifier, bundledTag: nil).isolatesSharedState else { return [own] }
        return (ClassicShortcutImport.domains + ["com.cmuxterm.app.nightly.cmux-next", "com.cmuxterm.app.nightly.cmux-next-stable"])
            .compactMap { $0 == bundleIdentifier ? own : UserDefaults(suiteName: $0) }
    }
}

/// One channel's classic imports against the settings file's ``ClassicImportRecord``.
@MainActor struct ClassicImportLedger {
    let settings: SettingsController
    /// This channel's defaults.
    let marker: UserDefaults
    /// The channels on the file (`UserDefaults.classicImportChannels`), `marker` first when it is not among them.
    let channels: [UserDefaults]
    let classicURL: URL?

    init(_ settings: SettingsController, marker: UserDefaults, channels: [UserDefaults] = [], classicURL: URL? = nil) {
        (self.settings, self.marker, self.classicURL) = (settings, marker, classicURL)
        self.channels = channels.contains { $0 === marker } ? channels : [marker] + channels
    }

    /// The file's record, first completed from the channels' markers: an import made before the record existed left
    /// only those. Which keys such an import brought is read from classic as it is now. Nil when no channel imported.
    @discardableResult
    func record() async throws -> ClassicImportRecord? {
        let record = await settings.file.classicImportRecord()
        var found: [ClassicImportRecord.Part: Set<String>] = [:]
        if record?.keys[.config] == nil, channels.contains(where: { $0.bool(forKey: SettingsController.classicConfigImportedKey) }) {
            // Classic's file may be broken now: the config import reports that itself.
            found[.config] = try? await settings.file.classicSettingKeys(from: classicURL ?? CmuxConfigFile.classicURL())
        }
        let preferences = Set(channels.flatMap { $0.stringArray(forKey: ClassicPreferenceImport.importedKey) ?? [] })
        if !preferences.isSubset(of: record?.keys[.preferences] ?? []) { found[.preferences] = preferences }
        // Each channel that imported read its own preferences first, then the others in order.
        let imported = channels.filter { $0.bool(forKey: ClassicShortcutImport.importedKey) }
        if record?.keys[.shortcuts] == nil, !imported.isEmpty {
            found[.shortcuts] = Set(imported.flatMap { channel in
                shortcuts(in: [channel] + channels.filter { $0 !== channel }).flatMap(\.keys)
            })
        }
        guard !found.isEmpty || (record == nil && channels.contains { Self.hasMarker($0) }) else { return record }
        return try await add(found, owns: Self.hasMarker(marker))
    }

    /// Whether another channel brought classic into the file first.
    func startedElsewhere() async throws -> Bool {
        try await record() != nil && !marker.bool(forKey: ClassicImportRecord.ownerKey)
    }

    /// Records imported `keys` beside the file; the channel that starts the record `owns` it.
    @discardableResult
    func add(_ keys: [ClassicImportRecord.Part: Set<String>] = [:], owns: Bool = true) async throws -> ClassicImportRecord {
        let (record, created) = try await settings.file.recordClassicImport(keys)
        if owns, created { marker.set(true, forKey: ClassicImportRecord.ownerKey) }
        return record
    }

    /// Writes an import's `edits` where the file holds no value, without the ones the settings' owner refuses. Returns
    /// whether it wrote. A write can land and still
    /// throw (the daemon's answer is lost when its connection drops), which leaves values and no marker: the keys that
    /// landed are recorded before the error goes on, so the retry never writes one the person removed meanwhile.
    @discardableResult
    func write(_ edits: [(path: [String], value: JSONValue)], as part: ClassicImportRecord.Part) async throws -> Bool {
        guard !edits.isEmpty else { return false }
        do {
            let applied = try await settings.file.setUnsetAccepted(edits)
            if !applied.isEmpty { await settings.reloadAfterWrite() }
            return !applied.isEmpty
        } catch {
            if let root = try? await settings.file.document() {
                let landed = edits.filter { root.value(at: $0.path) == $0.value }
                if !landed.isEmpty {
                    let keys = landed.reduce(into: Set<String>()) { $0.formUnion(ClassicImportRecord.leaves($1.value, at: $1.path)) }
                    _ = try? await add([part: keys])
                }
            }
            throw error
        }
    }

    /// The shortcuts recorded in classic for an action next has, with the keys the record keeps for each (next's ID
    /// and classic's, so a later rename still finds it).
    func shortcuts(in sources: [UserDefaults]) -> [(id: String, classicID: String, binding: JSONValue, keys: Set<String>)] {
        let registry = settings.applier.registry
        return ClassicShortcutImport.recorded(in: sources).sorted(by: { $0.key < $1.key }).compactMap { classicID, binding in
            let id = registry.canonicalID(for: ActionID(rawValue: classicID)).rawValue
            guard registry.descriptor(for: ActionID(rawValue: id)) != nil else { return nil }
            return (id, classicID, binding, Set([id, classicID].map { "shortcuts.bindings.\($0)" }))
        }
    }

    /// Whether `channel` ran any part of a classic import or upgrade.
    private static func hasMarker(_ channel: UserDefaults) -> Bool {
        [SettingsController.classicConfigImportedKey, ClassicShortcutImport.importedKey, ClassicUpgradeDefaults.terminalAppliedKey]
            .contains { channel.bool(forKey: $0) } || channel.stringArray(forKey: ClassicPreferenceImport.importedKey) != nil
    }
}
