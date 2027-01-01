import Foundation
import GhosttyNextKit

/// One finding about the user's Ghostty config (R92 diagnostics): a key
/// cmux does not apply, a keybind action cmux does not run, or a message
/// libghostty reported while it loaded the files.
public nonisolated struct GhosttyConfigDiagnostic: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        /// A config key in `GhosttyKeySupport.unsupported` the user set.
        case key
        /// A `keybind` action cmux does not run.
        case keybindAction = "keybind-action"
        /// libghostty could not read a line (unknown key, invalid value).
        case invalid
    }

    public var kind: Kind
    /// The key, the action name, or libghostty's message.
    public var name: String
    /// The file and 1-based line that set it, when known.
    public var file: String?
    public var line: Int?
    /// Nil for `invalid`.
    public var support: GhosttyUnsupported?

    public init(kind: Kind, name: String, file: String? = nil, line: Int? = nil, support: GhosttyUnsupported? = nil) {
        self.kind = kind
        self.name = name
        self.file = file
        self.line = line
        self.support = support
    }
}

/// A color the user's Ghostty config sets itself (`background = #1e1e2e`).
/// Ghostty applies the theme first and the config's own colors over it, so
/// no theme (cmux's or Ghostty's) can change this color while the line stays.
public nonisolated struct GhosttyColorOverride: Sendable, Hashable {
    /// The config key (`background`, `palette`, …).
    public var key: String
    /// The file and 1-based line of the assignment in effect.
    public var file: String
    public var line: Int

    public init(key: String, file: String, line: Int) {
        self.key = key
        self.file = file
        self.line = line
    }
}

/// What the main actor reads from the applied config for the diagnostics
/// (no file I/O): the unsupported keys with their sources, libghostty's
/// messages and the loaded files. `diagnostics()` adds the keybind lines,
/// read off the main actor.
public nonisolated struct GhosttyConfigDiagnosticsSnapshot: Sendable, Hashable {
    /// The loaded files, in load order.
    public let files: [String]
    /// Keys, ranked by file (index in `files`) and line.
    let keys: [Ranked]
    let invalid: [GhosttyConfigDiagnostic]
    /// The theme colors the user's files set themselves, in load order.
    public let colorOverrides: [GhosttyColorOverride]

    struct Ranked: Sendable, Hashable {
        var rank: Int
        var line: Int
        var diagnostic: GhosttyConfigDiagnostic
    }

    init(files: [String], keys: [Ranked], invalid: [GhosttyConfigDiagnostic], colorOverrides: [GhosttyColorOverride] = []) {
        self.files = files
        self.keys = keys
        self.invalid = invalid
        self.colorOverrides = colorOverrides
    }

    /// A snapshot with these findings and no files to scan (tests).
    public init(diagnostics: [GhosttyConfigDiagnostic], files: [String] = [], colorOverrides: [GhosttyColorOverride] = []) {
        self.files = files
        self.colorOverrides = colorOverrides
        var rankedKeys: [Ranked] = []
        var invalidItems: [GhosttyConfigDiagnostic] = []
        rankedKeys.reserveCapacity(diagnostics.count)
        for item in diagnostics {
            if item.kind == .invalid {
                invalidItems.append(item)
            } else {
                rankedKeys.append(Ranked(rank: 0, line: rankedKeys.count, diagnostic: item))
            }
        }
        keys = rankedKeys
        invalid = invalidItems
    }

    /// Every finding: the keys and the keybind lines whose action cmux does
    /// not run (`GhosttyActionSupport`), in load order, then libghostty's
    /// messages. Reads the loaded files off the main actor.
    @concurrent public func diagnostics() async -> [GhosttyConfigDiagnostic] {
        var found = keys
        for (rank, file) in files.enumerated() {
            // concurrency-allow: @concurrent, so this read never runs on the main actor.
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            for (line, action) in GhosttyRuntime.unsupportedKeybindActions(in: text) {
                found.append(Ranked(rank: rank, line: line, diagnostic: GhosttyConfigDiagnostic(
                    kind: .keybindAction, name: action.name, file: file, line: line, support: action.support)))
            }
        }
        found.sort { ($0.rank, $0.line, $0.diagnostic.name) < ($1.rank, $1.line, $1.diagnostic.name) }
        return found.map(\.diagnostic) + invalid
    }

    /// Memoizes symlink resolution per snapshot so repeated keys from the same config file resolve once.
    nonisolated static func resolvedPath(_ path: String, cache: inout [String: String],
                                         resolve: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) -> String {
        if let cached = cache[path] { return cached }
        let canonical = resolve(path)
        cache[path] = canonical
        return canonical
    }
}

extension GhosttyRuntime {
    /// The applied config's diagnostics snapshot; nil when none loaded.
    public var configDiagnosticsSnapshot: GhosttyConfigDiagnosticsSnapshot? {
        guard let config else { return nil }
        return Self.snapshot(of: config)
    }

    /// The diagnostics of the file at `path` loaded alone with its includes,
    /// as libghostty loads a config file (tests).
    public static func configDiagnostics(configFile path: String) async -> [GhosttyConfigDiagnostic] {
        guard let config = ghostty_config_new() else { return [] }
        ghostty_config_load_file(config, path)
        ghostty_config_load_recursive_files(config)
        ghostty_config_finalize(config)
        let snapshot = snapshot(of: config)
        ghostty_config_free(config)
        return await snapshot.diagnostics()
    }

    /// The color overrides of the file at `path` with its includes, then `theme` loaded the way
    /// cmux.json's theme line is (tests).
    static func colorOverrides(configFile path: String, theme: String? = nil) -> [GhosttyColorOverride] {
        guard let config = ghostty_config_new() else { return [] }
        defer { ghostty_config_free(config) }
        ghostty_config_load_file(config, path)
        ghostty_config_load_recursive_files(config)
        if let line = themeOverrideLine(theme) {
            line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "cmux.json") }
        }
        ghostty_config_finalize(config)
        return snapshot(of: config).colorOverrides
    }

    /// Unsupported keys the user's files set (libghostty's own source of
    /// each key, so includes and the last assignment count as in Ghostty;
    /// cmux's built-in defaults are not files and never show), libghostty's
    /// messages and the loaded files.
    static func snapshot(of config: ghostty_config_t) -> GhosttyConfigDiagnosticsSnapshot {
        let files = loadedFiles(of: config)
        var resolvedCache: [String: String] = [:], order: [String: Int] = [:]
        for (index, file) in files.enumerated() {
            let canonical = GhosttyConfigDiagnosticsSnapshot.resolvedPath(file, cache: &resolvedCache)
            if order[canonical] == nil { order[canonical] = index }
        }
        var keys: [GhosttyConfigDiagnosticsSnapshot.Ranked] = []
        for (key, support) in GhosttyKeySupport.unsupported {
            var source = ghostty_config_source_s()
            guard key.withCString({ ghostty_config_key_source(config, $0, UInt(key.utf8.count), &source) }),
                  let pointer = source.path else { continue }
            let path = String(cString: pointer)
            guard let rank = order[GhosttyConfigDiagnosticsSnapshot.resolvedPath(path, cache: &resolvedCache)] else { continue }
            let line = Int(source.line)
            keys.append(.init(rank: rank, line: line, diagnostic: GhosttyConfigDiagnostic(kind: .key, name: key, file: path, line: line,
                                                                                         support: support)))
        }
        let invalid = (0..<ghostty_config_diagnostics_count(config)).map { index in
            GhosttyConfigDiagnostic(kind: .invalid, name: String(cString: ghostty_config_get_diagnostic(config, index).message))
        }
        return GhosttyConfigDiagnosticsSnapshot(files: files, keys: keys, invalid: invalid,
                                                colorOverrides: colorOverrides(of: config, order: order, resolvedCache: &resolvedCache))
    }

    /// The color keys a theme sets; a user file that sets one wins over every theme.
    public nonisolated static let themeColorKeys = ["background", "foreground", "cursor-color", "cursor-text",
                                                    "selection-background", "selection-foreground", "palette"]

    /// The theme colors whose assignment in effect comes from one of the user's files (`order`),
    /// not from a theme file, cmux's defaults or cmux.json's theme lines (those are no loaded file).
    private nonisolated static func colorOverrides(of config: ghostty_config_t, order: [String: Int],
                                                   resolvedCache: inout [String: String]) -> [GhosttyColorOverride] {
        var ranked: [(rank: Int, override: GhosttyColorOverride)] = []
        for key in themeColorKeys {
            var source = ghostty_config_source_s()
            guard key.withCString({ ghostty_config_key_source(config, $0, UInt(key.utf8.count), &source) }),
                  let pointer = source.path else { continue }
            let path = String(cString: pointer)
            let file = GhosttyConfigDiagnosticsSnapshot.resolvedPath(path, cache: &resolvedCache)
            let inThemes = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent == "themes"
                || (file != path && URL(fileURLWithPath: file).deletingLastPathComponent().lastPathComponent == "themes")
            guard let rank = order[file], !inThemes else { continue }
            ranked.append((rank, GhosttyColorOverride(key: key, file: path, line: Int(source.line))))
        }
        return ranked.sorted { ($0.rank, $0.override.line) < ($1.rank, $1.override.line) }.map(\.override)
    }

    /// The `keybind` lines of one file whose action is in `GhosttyActionSupport.unsupported`, by 1-based line.
    nonisolated static func unsupportedKeybindActions(in text: String) -> [(Int, (name: String, support: GhosttyUnsupported))] {
        GhosttyConfigLineScanner.unsupportedKeybindActions(in: text)
    }
}
