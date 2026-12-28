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
        keys = diagnostics.filter { $0.kind != .invalid }.enumerated().map { Ranked(rank: 0, line: $0.offset, diagnostic: $0.element) }
        invalid = diagnostics.filter { $0.kind == .invalid }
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
        var order: [String: Int] = [:]
        for (index, file) in files.enumerated() where order[resolved(file)] == nil {
            order[resolved(file)] = index
        }
        var keys: [GhosttyConfigDiagnosticsSnapshot.Ranked] = []
        for (key, support) in GhosttyKeySupport.unsupported {
            var source = ghostty_config_source_s()
            let found = key.withCString { ghostty_config_key_source(config, $0, UInt(key.utf8.count), &source) }
            guard found, let pointer = source.path else { continue }
            let path = String(cString: pointer)
            guard let rank = order[resolved(path)] else { continue }
            let line = Int(source.line)
            keys.append(.init(rank: rank, line: line, diagnostic: GhosttyConfigDiagnostic(kind: .key, name: key, file: path, line: line,
                                                                                         support: support)))
        }
        let invalid = (0..<ghostty_config_diagnostics_count(config)).map { index in
            GhosttyConfigDiagnostic(kind: .invalid, name: String(cString: ghostty_config_get_diagnostic(config, index).message))
        }
        return GhosttyConfigDiagnosticsSnapshot(files: files, keys: keys, invalid: invalid,
                                                colorOverrides: colorOverrides(of: config, order: order))
    }

    /// The color keys a theme sets; a user file that sets one wins over every theme.
    public nonisolated static let themeColorKeys = ["background", "foreground", "cursor-color", "cursor-text",
                                                    "selection-background", "selection-foreground", "palette"]

    /// The theme colors whose assignment in effect comes from one of the user's files (`order`),
    /// not from a theme file, cmux's defaults or cmux.json's theme lines (those are no loaded file).
    private nonisolated static func colorOverrides(of config: ghostty_config_t, order: [String: Int]) -> [GhosttyColorOverride] {
        var ranked: [(rank: Int, override: GhosttyColorOverride)] = []
        for key in themeColorKeys {
            var source = ghostty_config_source_s()
            let found = key.withCString { ghostty_config_key_source(config, $0, UInt(key.utf8.count), &source) }
            guard found, let pointer = source.path else { continue }
            let path = String(cString: pointer)
            let file = resolved(path)
            // A file in a themes folder (as named, or after its links) is the theme itself.
            let inThemes = [path, file].contains { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent == "themes" }
            guard let rank = order[file], !inThemes else { continue }
            ranked.append((rank, GhosttyColorOverride(key: key, file: path, line: Int(source.line))))
        }
        return ranked.sorted { ($0.rank, $0.override.line) < ($1.rank, $1.override.line) }.map(\.override)
    }

    /// The `keybind` lines of one file whose action is in
    /// `GhosttyActionSupport.unsupported`, by 1-based line. Lines as
    /// Ghostty's config reader takes them (trimmed, `#` comments, one pair
    /// of quotes around the value); the action after the trigger as its
    /// binding parser finds it (flags, then the first `=` that is not
    /// followed by `+` or `=`).
    nonisolated static func unsupportedKeybindActions(in text: String) -> [(Int, (name: String, support: GhosttyUnsupported))] {
        var copy = text
        let fast: [(Int, (name: String, support: GhosttyUnsupported))]? = copy.withUTF8 { buf in
            let count = buf.count
            var found: [(Int, (name: String, support: GhosttyUnsupported))] = []
            var lineNumber = 1
            var lineStart = 0
            var i = 0
            var prevCR = false
            while i <= count {
                let atEnd = (i == count)
                if atEnd || (buf[i] == 0x0A && !prevCR) {
                    let (lo, hi) = GhosttyConfigLineScanner.trimLineSet(buf, lo: lineStart, hi: i)
                    if hi - lo >= 9, buf[lo] == 0x6B, // 'k'
                       let eq = GhosttyConfigLineScanner.findByte(buf, lo: lo, hi: hi, byte: 0x3D) {
                        guard let (kLo, kHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: lo, hi: eq) else { return nil }
                        if GhosttyConfigLineScanner.equals(buf, lo: kLo, hi: kHi, "keybind") {
                            guard let (rawVLo, rawVHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: eq + 1, hi: hi) else { return nil }
                            var vLo = rawVLo, vHi = rawVHi
                            if vHi - vLo >= 2, buf[vLo] == 0x22, buf[vHi - 1] == 0x22 { vLo += 1; vHi -= 1 }
                            if let action = keybindAction(GhosttyConfigLineScanner.decode(buf, lo: vLo, hi: vHi)) {
                                let name: String
                                if let colon = action.firstIndex(of: ":") {
                                    let head = action[..<colon]
                                    name = head.isEmpty ? action : String(head)
                                } else {
                                    name = action
                                }
                                if let support = GhosttyActionSupport.unsupported[name] {
                                    found.append((lineNumber, (name, support)))
                                }
                            }
                        }
                    }
                    lineNumber += 1
                    lineStart = i + 1
                    prevCR = false
                } else {
                    prevCR = (buf[i] == 0x0D)
                }
                i += 1
            }
            return found
        }
        if let fast { return fast }
        var found: [(Int, (name: String, support: GhosttyUnsupported))] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: GhosttyColorOverride.lineTrimSet)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "="),
                  line[..<equals].trimmingCharacters(in: .whitespaces) == "keybind" else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            guard let action = keybindAction(value) else { continue }
            let name = action.split(separator: ":", maxSplits: 1).first.map(String.init) ?? action
            if let support = GhosttyActionSupport.unsupported[name] { found.append((index + 1, (name, support))) }
        }
        return found
    }

    /// The action of one `keybind` value, or nil (`clear`, no action).
    private nonisolated static func keybindAction(_ value: String) -> String? {
        var input = Substring(value)
        while let colon = input.firstIndex(of: ":") {
            let flag = input[..<colon]
            if flag == "global" || flag == "all" || flag == "unconsumed" || flag == "performable" {
                input = input[input.index(after: colon)...]
            } else {
                break
            }
        }
        var search = input.startIndex
        while let equals = input[search...].firstIndex(of: "=") {
            let next = input.index(after: equals)
            if next < input.endIndex, input[next] == "+" || input[next] == "=" {
                search = next
                continue
            }
            let tail = input[next...]
            let utf8 = tail.utf8
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end, utf8[start] == 0x20 || utf8[start] == 0x09 { start = utf8.index(after: start) }
            if start < end, utf8[start] < 0x80 {
                while end > start {
                    let prev = utf8.index(before: end)
                    let b = utf8[prev]
                    if b == 0x20 || b == 0x09 { end = prev } else if b >= 0x80 { start = end; break } else { break }
                }
                if start < end { return String(tail[start..<end]) }
                if start == utf8.endIndex { return nil }
            }
            let action = tail.trimmingCharacters(in: .whitespaces)
            return action.isEmpty ? nil : action
        }
        return nil
    }

    /// One spelling per file (`/var` and `/private/var` are the same file).
    private nonisolated static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
