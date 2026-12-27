public import CmuxNextActions
import Foundation

/// Who writes a setting (SECURITY, agent_settable enforcement). The one rule, at the one write
/// path (`SettingsController.setSetting` / `resetAllSettings`): the user may write any unmanaged
/// key; every other caller (cli, mcp, script, remote, a page) may write only
/// `SettingsSchema.agentSettableKeys`, else `SettingUserOnly`. Managed keys are refused for all.
/// There is no default: every caller says who it acts for.
public nonisolated enum SettingWriter: Sendable, Hashable {
    /// A person: a gesture in the app's own UI, or a call a native confirmation approved.
    case user
    /// Anyone else, by origin name (`cli`, `mcp`, `script`, `remote`, `page`).
    case caller(String)

    /// The writer of an action run's origin.
    public init(_ origin: ActionOrigin) {
        self = origin == .user ? .user : .caller(origin.rawValue)
    }

    /// The writer of the action run in progress (`ActionRunScope.current`); outside a run the
    /// write comes from a direct gesture in the app's own UI (a click, a drag), so `user`.
    public static func currentRun() -> SettingWriter {
        ActionRunScope.current.map { SettingWriter($0.origin) } ?? .user
    }

    /// Whether this writer may change `descriptor`.
    public func mayWrite(_ descriptor: SettingDescriptor) -> Bool {
        self == .user || SettingsSchema.agentSettableKeys.contains(descriptor.id)
    }
}

extension SettingsSchema {
    /// Whether the `--confirm` sheet of a write to `path` counts only the person's own click or key at
    /// this Mac, never one a process posted: a security setting, or an object that holds one.
    /// Any spelling of one counts ([`spelledParts`]).
    public nonisolated static func needsPersonHere(_ path: [String]) -> Bool { !protectedSettings(at: path).isEmpty }

    /// The security settings a raw write at `path` changes: one it names in any spelling, one inside it, and one
    /// whose older name it is (``olderNames(of:)``: a file from an earlier version still sets the row there).
    nonisolated static func protectedSettings(at path: [String]) -> [SettingDescriptor] {
        let parts = spelledParts(path)
        return all.filter { row in
            row.isProtected && (spells(parts, row) || olderNames(of: row).contains { spells(parts, $0) })
        }
    }

    /// The names classic gave a security setting: the app moves each to the setting at its next launch
    /// (`migrate.classic`). The list is cmux-config's; its test `the_classic_names_of_the_security_settings` names these.
    private nonisolated static let classicNames: [String: [[String]]] = [
        "agents.providers.claude.path": [["integrations", "claudeCode", "customClaudePath"], ["automation", "claudeBinaryPath"]],
        "terminal.linkOpener.default": [["browser", "interceptTerminalOpenCommandInCmuxBrowser"]],
    ]

    private nonisolated static func olderNames(of row: SettingDescriptor) -> [[String]] {
        RenamedSettingKeys.legacyPaths(for: row.path) + (classicNames[row.id] ?? [])
    }

    /// The security setting whose older name `path` is; nil for the setting's own path and any other.
    public nonisolated static func protectedSetting(replacing path: [String]) -> SettingDescriptor? {
        let parts = spelledParts(path)
        return all.first { row in
            row.isProtected && !spells(parts, row) && olderNames(of: row).contains { spells(parts, $0) }
        }
    }

    /// The setting `path` spells in another way than its own: a path element with a dot in it,
    /// another case, quotes, or a path above or inside one. nil for a setting's own path and for a
    /// path that names none.
    public nonisolated static func otherSpelling(_ path: [String]) -> SettingDescriptor? {
        guard descriptor(for: path) == nil else { return nil }
        let parts = spelledParts(path)
        return all.first { !$0.path.starts(with: path) && spells(parts, $0) }
    }

    /// The parts a path spells, whatever separates them and in any case (cmux-config `keypath::spelled_parts`).
    private nonisolated static func spelledParts(_ path: [String]) -> [String] {
        path.flatMap { $0.split { !($0.isLetter || $0.isNumber || $0 == "_") } }.map { $0.lowercased() }
    }

    /// Whether `parts` name the setting, a place inside it, or an object above it.
    private nonisolated static func spells(_ parts: [String], _ descriptor: SettingDescriptor) -> Bool { spells(parts, descriptor.path) }

    private nonisolated static func spells(_ parts: [String], _ path: [String]) -> Bool {
        zip(parts, path).allSatisfy { $0 == $1.lowercased() }
    }
}

/// A write by a non-user caller to a key only the user may change.
public nonisolated struct SettingUserOnly: Error, Sendable, CustomStringConvertible, Equatable {
    public let key: String
    public let writer: SettingWriter

    public init(key: String, writer: SettingWriter) {
        self.key = key
        self.writer = writer
    }

    public var description: String {
        "\(key) can be changed only by you, in Settings (agents, scripts and pages cannot change it)"
    }
}

/// A write to a path that spells a setting another way than its own (``SettingsSchema/otherSpelling(_:)``).
public nonisolated struct SettingMisspelled: Error, Sendable, CustomStringConvertible, Equatable {
    public let written: String
    public let key: String

    public init(written: String, key: String) {
        self.written = written
        self.key = key
    }

    public var description: String { "'\(written)' is not a setting's own path; set '\(key)' by its key" }
}
