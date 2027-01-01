public import CmuxNextBrowserImport
import Foundation

/// A kind of thing on this Mac that cmux can bring over.
public nonisolated enum ImportSourceKind: String, Codable, Sendable, CaseIterable, Hashable {
    /// A browser's profiles: history, bookmarks, cookies.
    case browser
    /// Claude Code's sessions (`~/.claude/projects`).
    case claudeCode
    /// Codex's threads (`~/.codex/sessions`).
    case codex
    /// Ghostty's config, which cmux terminals already read.
    case ghostty
    /// iTerm2's profiles (colors).
    case iterm2
    /// cmux Classic's saved workspaces.
    case cmuxClassic
    /// Legacy Conductor import jobs from older versions.
    case conductor
    /// Another cmux install on this Mac (a DEV build, NIGHTLY, RC, the release): its settings and
    /// setup, as `cmux import --from KEY` plans them.
    case cmuxInstall
}

/// What `cmux import --from KEY`'s dry run counts for another cmux install, summed over its categories.
public nonisolated struct InstallImportCounts: Codable, Sendable, Hashable {
    /// The install's key (`cmux import --from` takes it).
    public var key: String
    /// Items this build lacks, which Import adds.
    public var add: Int
    /// Items this build has with another value: Import keeps them, Replace takes the other's.
    public var differs: Int
    /// What Import makes through the app (workspaces, browser profiles, the Chief's memory).
    public var steps: Int

    public init(key: String, add: Int, differs: Int, steps: Int) {
        self.key = key
        self.add = add
        self.differs = differs
        self.steps = steps
    }

    /// Import (adds only) changes something.
    public var adds: Bool { add > 0 || steps > 0 }
}

/// What a scan found for one source, from folder listings and file
/// existence only: no browsing data, no Keychain item, no prompt.
public nonisolated struct ImportFinding: Codable, Sendable, Hashable, Identifiable {
    /// Whether the source can be brought over now.
    public nonisolated enum Access: String, Codable, Sendable, Hashable {
        /// One click imports it.
        case ready
        /// macOS keeps the data behind Full Disk Access (Safari).
        case needsFullDiskAccess
        /// cmux already uses it as it is (Ghostty's config).
        case inUse
    }

    /// One profile of a browser or iTerm2, by its folder (or profile) name.
    public nonisolated struct Profile: Codable, Sendable, Hashable {
        /// The profile folder ("Default", "Profile 2", "Profiles/ab12.default") or iTerm2's profile name.
        public var directoryName: String
        /// The kinds whose file is in the folder.
        public var kinds: [ImportDataKind]

        public init(directoryName: String, kinds: [ImportDataKind]) {
            self.directoryName = directoryName
            self.kinds = kinds
        }
    }

    /// `browser.<id>`, `agents.claudeCode`, `agents.codex`, `terminal.ghostty`, `terminal.iterm2`, `cmux.classic`,
    /// `cmux.install.<key>`, `cloud.moveThisMac`.
    public var id: String
    public var kind: ImportSourceKind
    /// The browser, for `.browser`.
    public var browser: ImportBrowser?
    /// The name people know it by ("Chrome", "Claude Code").
    public var name: String
    /// Browser profiles (only those not imported yet) or iTerm2 profiles.
    public var profiles: [Profile]
    /// Sessions, threads or workspaces, for agent and Classic sources.
    public var count: Int?
    public var access: Access
    /// The dry run's counts, for `.cmuxInstall`.
    public var install: InstallImportCounts?
    /// The install's bundle id, for its icon (`.cmuxInstall`).
    public var bundleID: String?

    public init(id: String, kind: ImportSourceKind, browser: ImportBrowser? = nil, name: String,
                profiles: [Profile] = [], count: Int? = 0, access: Access = .ready,
                install: InstallImportCounts? = nil, bundleID: String? = nil) {
        self.id = id
        self.kind = kind
        self.browser = browser
        self.name = name
        self.profiles = profiles
        self.count = count
        self.access = access
        self.install = install
        self.bundleID = bundleID
    }

    /// Another cmux install's card id: `cmux.install.<key>`.
    public static func installID(_ key: String) -> String { "cmux.install.\(key)" }

    /// The install key in a `cmux.install.<key>` card id.
    public static func installKey(_ id: String) -> String? {
        let prefix = "cmux.install."
        guard id.hasPrefix(prefix), id.count > prefix.count else { return nil }
        return String(id.dropFirst(prefix.count))
    }

    /// Nothing new to bring now (cmux Classic's saved session is all here already): only
    /// Settings › Import lists it, to run the import again.
    public var offersNothingNew: Bool { kind == .cmuxClassic && count == 0 }

    private static let orderedKinds: [ImportDataKind] =
        [.history, .bookmarks] + ImportDataKind.allCases.filter { $0 != .history && $0 != .bookmarks }

    @inline(__always)
    private static func kindBit(_ kind: ImportDataKind) -> UInt8 {
        switch kind {
        case .bookmarks: 1 << 0
        case .history: 1 << 1
        case .openTabs: 1 << 2
        case .extensions: 1 << 3
        case .passwords: 1 << 4
        case .cookies: 1 << 5
        case .searchEngines: 1 << 6
        }
    }

    /// Every kind any profile holds, in `ImportDataKind` order.
    public var kinds: [ImportDataKind] {
        // History first, as the cards name them ("history, bookmarks and cookies"), then the rest.
        var mask: UInt8 = 0
        for profile in profiles {
            for kind in profile.kinds { mask |= Self.kindBit(kind) }
        }
        guard mask != 0 else { return [] }
        var result: [ImportDataKind] = []
        result.reserveCapacity(mask.nonzeroBitCount)
        for kind in Self.orderedKinds where (mask & Self.kindBit(kind)) != 0 {
            result.append(kind)
        }
        return result
    }

    /// What has to change for a dismissed card to come back: a new profile
    /// or a new kind of data, or the source appearing again. Counts that
    /// grow every day (sessions, history) are left out on purpose, so a
    /// dismiss is not undone by ordinary use.
    public var fingerprint: String {
        switch kind {
        case .browser, .iterm2:
            // One entry per profile and kind, so a profile imported elsewhere (fewer entries)
            // keeps the card dismissed and only a new one brings it back (ImportSuggestionState.hides).
            var totalEntries = 0
            for profile in profiles { totalEntries += profile.kinds.count }
            var held: [String] = []
            held.reserveCapacity(totalEntries)
            for profile in profiles {
                for kind in profile.kinds {
                    held.append("\(profile.directoryName)=\(kind.rawValue)")
                }
            }
            held.sort()
            var out = ""
            out.reserveCapacity(id.utf8.count + access.rawValue.utf8.count + 1 + totalEntries * 20)
            out.append(id)
            out.append("|")
            out.append(access.rawValue)
            for entry in held {
                out.append("|")
                out.append(entry)
            }
            return out
        case .claudeCode, .codex, .ghostty, .cmuxClassic, .conductor, .cmuxInstall:
            return "\(id)|\(access.rawValue)"
        }
    }
}
