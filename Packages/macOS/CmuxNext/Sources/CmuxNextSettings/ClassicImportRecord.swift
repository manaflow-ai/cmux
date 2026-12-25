import Foundation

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

    /// Adds `keys` to the record on disk now; `created` when there was none. Another running channel can add its own at
    /// the same moment, so the read and the write hold a lock on the settings folder (which leaves no file behind).
    func recordClassicImport(_ keys: [ClassicImportRecord.Part: Set<String>]) throws -> (record: ClassicImportRecord, created: Bool) {
        let folder = open(url.resolvingSymlinksInPath().deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(folder) }
        guard flock(folder, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let before = classicImportRecord()
        var record = before ?? ClassicImportRecord()
        record.add(keys)
        if record != before { try writeBeside(suffix: ClassicImportRecord.suffix, text: record.text) }
        return (record, before == nil)
    }
}
