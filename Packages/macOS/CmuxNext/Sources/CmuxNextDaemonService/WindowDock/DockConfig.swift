public import CmuxNextCompat
public import Foundation

/// The Dock sidebar's controls (cmux#74660): `dock.json` beside the settings file, in classic cmux's format
/// (`{"controls": [{"id", "title", "type", "command", "url", "cwd", "height", "env"}]}`, cmux.com/docs/dock).
/// Toggle Right Dock (Cmd-Opt-B) on a window with no right dock seeds its new workspace from NEXT's `dock.json`
/// (`~/.config/cmux-next/dock.json`), falling back to classic cmux's `~/.config/cmux/dock.json` (or classic's
/// saved session Dock) so users moving from classic keep their Dock. Pure: reading, checking and planning only;
/// the App builds the panes.
public nonisolated struct DockConfig: Equatable, Sendable {
    /// What a control opens.
    public enum Kind: Equatable, Sendable {
        /// A terminal that runs `command` (then stays open on a login shell).
        case terminal(command: String)
        /// A browser tab on `url`.
        case browser(url: String)
    }

    /// One control, as the file has it.
    public struct Control: Equatable, Sendable {
        public var id: String
        public var title: String
        public var kind: Kind
        /// Absolute, `~`-relative, or relative to the home folder; nil: the home folder.
        public var cwd: String?
        /// The height classic asked for, in points; here a weight among the panes.
        public var height: Double?
        public var env: [String: String]

        public init(id: String, title: String? = nil, kind: Kind, cwd: String? = nil, height: Double? = nil,
                    env: [String: String] = [:]) {
            self.id = id
            self.title = title ?? id
            self.kind = kind
            self.cwd = cwd
            self.height = height
            self.env = env
        }
    }

    /// One pane of the seeded Dock: what it opens, in which folder, with which environment, and its share of the
    /// column's height.
    public struct Pane: Equatable, Sendable {
        public var kind: Kind
        public var directory: String
        public var env: [String: String]
        public var weight: Double
    }

    /// A read of the file.
    public enum Load: Equatable, Sendable {
        /// No file: the Dock opens one terminal, as Toggle Right Dock always did.
        case missing
        case loaded(DockConfig)
        /// The file is there but does not load; the reason is for the log (English, never shown).
        case broken(String)
    }

    public var controls: [Control]

    public init(controls: [Control]) { self.controls = controls }

    /// The environment key the seeded terminal reads its command from (``startupCommand``), so a command is never
    /// quoted into a shell line.
    public static let commandKey = "CMUX_DOCK_COMMAND"
    /// Classic's dock control identity keys injected into terminal controls.
    public static let controlIDKey = "CMUX_DOCK_CONTROL_ID"
    public static let controlTitleKey = "CMUX_DOCK_CONTROL_TITLE"

    /// The line each seeded terminal's shell runs: the control's command, then a login shell, so quitting the tool
    /// (or Ctrl-C) leaves a prompt in the pane instead of closing it, as classic's Dock did. POSIX shells and fish
    /// read it alike.
    public static let startupCommand = #"trap : INT 2>/dev/null; eval "$CMUX_DOCK_COMMAND"; printf '\n'; exec "$SHELL" -l"#

    /// `dock.json` in `configDirectory` (``BuildStatePaths/configDirectory``: each DEV build has its own).
    public static func file(in configDirectory: URL) -> URL {
        configDirectory.appending(path: "dock.json", directoryHint: .notDirectory)
    }

    /// Classic cmux's global `dock.json`, resolved through ``BuildStatePaths`` so DEV builds stay isolated.
    public static func classicFile(
        paths: BuildStatePaths = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        paths.classicDockConfigFile(environment: environment)
    }

    /// Reads NEXT's `dock.json` first; when missing there, falls back to classic cmux's `dock.json` (`classicURL`)
    /// without modifying classic's file.
    public static func loadWithClassicFallback(configDirectory: URL, classicURL: URL?) -> Load {
        let next = load(file(in: configDirectory))
        guard case .missing = next, let classicURL else { return next }
        return load(classicURL)
    }

    /// Reads and checks `url` (a blocking file read: call it on a blocking lane).
    public static func load(_ url: URL) -> Load {
        let data: Data
        do {
            data = try Data(blockingContentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            return .broken("\(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
        do {
            return .loaded(try decode(data))
        } catch {
            return .broken("\(url.path(percentEncoded: false)): \(error.reason)")
        }
    }

    /// Why a file does not load.
    public struct Failure: Error, Equatable {
        public var reason: String
    }

    /// Parses and checks a `dock.json` body with classic's rules: a non-blank unique `id` per control, a
    /// `command` for a terminal and a `url` for a browser. A `chief` control (classic's Dock Chief) has no NEXT
    /// counterpart and is left out.
    public static func decode(_ data: Data) throws(Failure) -> DockConfig {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw Failure(reason: "not JSON")
        }
        guard let object = root as? [String: Any] else { throw Failure(reason: "the file is not a JSON object") }
        guard let list = object["controls"] as? [Any] else { throw Failure(reason: "\"controls\" must be a list") }
        var controls: [Control] = []
        controls.reserveCapacity(list.count)
        var seen: Set<String> = []
        seen.reserveCapacity(list.count)
        for (index, entry) in list.enumerated() {
            guard let fields = entry as? [String: Any] else { throw Failure(reason: "control \(index + 1) is not an object") }
            let id = trimmed(fields["id"]) ?? ""
            guard !id.isEmpty else { throw Failure(reason: "control \(index + 1) has a blank id") }
            guard seen.insert(id).inserted else { throw Failure(reason: "two controls are named \(id)") }
            let kind: Kind
            switch parseControlType(fields["type"]) {
            case .terminal:
                guard let command = trimmed(fields["command"]), !command.isEmpty else {
                    throw Failure(reason: "control \(id) has no command")
                }
                kind = .terminal(command: command)
            case .browser:
                guard let url = trimmed(fields["url"]), !url.isEmpty else { throw Failure(reason: "control \(id) has no url") }
                kind = .browser(url: url)
            case .chief:
                continue
            case .unknown(let other):
                throw Failure(reason: "control \(id) has type \(other): terminal or browser")
            }
            var env: [String: String] = [:]
            if let values = fields["env"] as? [String: Any] {
                env.reserveCapacity(values.count)
                for (key, value) in values {
                    guard let text = value as? String else { throw Failure(reason: "control \(id): env \(key) is not a string") }
                    env[key] = text
                }
            }
            let height = (fields["height"] as? NSNumber).map(\.doubleValue).flatMap { $0 > 0 ? $0 : nil }
            controls.append(Control(id: id, title: trimmed(fields["title"]).flatMap { $0.isEmpty ? nil : $0 }, kind: kind,
                                    cwd: trimmed(fields["cwd"]).flatMap { $0.isEmpty ? nil : $0 }, height: height, env: env))
        }
        return DockConfig(controls: controls)
    }

    /// The panes to build, top to bottom, with folders resolved against `home` (classic's global Dock: an absolute
    /// `cwd` as is, `~` from the home folder, a relative one under it, none: the home folder). A control with no
    /// height weighs as much as the mean of those that have one (1 when none has).
    public func panes(home: String) -> [Pane] {
        var heightSum = 0.0
        var heightCount = 0
        for control in controls {
            if let h = control.height { heightSum += h; heightCount += 1 }
        }
        let fallback = heightCount == 0 ? 1.0 : heightSum / Double(heightCount)
        var result: [Pane] = []
        result.reserveCapacity(controls.count)
        for control in controls {
            let weight = control.height ?? fallback
            switch control.kind {
            case .terminal(let command):
                var env = control.env
                env.reserveCapacity(control.env.count + 3)
                if env[Self.controlIDKey] == nil { env[Self.controlIDKey] = control.id }
                if env[Self.controlTitleKey] == nil { env[Self.controlTitleKey] = control.title }
                env[Self.commandKey] = command
                result.append(Pane(kind: control.kind, directory: Self.directory(control.cwd, home: home), env: env, weight: weight))
            case .browser:
                result.append(Pane(kind: control.kind, directory: home, env: [:], weight: weight))
            }
        }
        return result
    }

    /// The split ratios of a column whose panes are split off one under another (each split keeps the pane above
    /// as its first half): split k gives its first pane `weights[k]` of what is left from k down. Empty for one pane.
    public static func ratios(_ weights: [Double]) -> [Double] {
        let count = weights.count
        guard count > 1 else { return [] }
        var out = [Double](repeating: 0, count: count - 1)
        var suffix = weights[count - 1]
        var index = count - 2
        while index >= 0 {
            suffix += weights[index]
            out[index] = suffix > 0 ? weights[index] / suffix : 1 / Double(count - index)
            index -= 1
        }
        return out
    }

    /// A control's folder: `cwd` resolved against `home`.
    public static func directory(_ cwd: String?, home: String) -> String {
        guard let cwd, !cwd.isEmpty, cwd != "." else { return home }
        let first = cwd.utf8.first
        if first == 0x2F { return cwd } // '/'
        if first == 0x7E { // '~'
            if cwd.utf8.count == 1 { return home }
            let second = cwd.utf8[cwd.utf8.index(after: cwd.utf8.startIndex)]
            if second == 0x2F {
                let tailStart = cwd.utf8.index(cwd.utf8.startIndex, offsetBy: 2)
                if let fast = fastAppendPath(home: home, component: cwd[tailStart...]) { return fast }
                return (home as NSString).appendingPathComponent(String(cwd[tailStart...]))
            }
        }
        if let fast = fastAppendPath(home: home, component: cwd[...]) { return fast }
        return (home as NSString).appendingPathComponent(cwd)
    }

    private static func fastAppendPath(home: String, component: Substring) -> String? {
        guard !home.isEmpty, !component.isEmpty else { return nil }
        let homeOK: Bool = home.utf8.withContiguousStorageIfAvailable { h in
            guard h[h.count - 1] != 0x2F else { return false }
            var prevSlash = false
            for b in h {
                if b == 0x2F { if prevSlash { return false }; prevSlash = true } else { prevSlash = false }
            }
            return true
        } ?? false
        guard homeOK else { return nil }
        let compOK: Bool = component.utf8.withContiguousStorageIfAvailable { c in
            guard c[0] != 0x2F && c[c.count - 1] != 0x2F else { return false }
            var prevSlash = false
            for b in c {
                if b == 0x2F { if prevSlash { return false }; prevSlash = true } else { prevSlash = false }
            }
            return true
        } ?? false
        guard compOK else { return nil }
        var out = ""
        out.reserveCapacity(home.utf8.count + 1 + component.utf8.count)
        out.append(home)
        out.append("/")
        out.append(contentsOf: component)
        return out
    }

    private enum ControlType { case terminal, browser, chief, unknown(String) }

    private static func parseControlType(_ value: Any?) -> ControlType {
        guard let raw = value as? String else { return .terminal }
        let fast: ControlType? = raw.utf8.withContiguousStorageIfAvailable { buf -> ControlType? in
            var s = 0; var e = buf.count
            while s < e { let b = buf[s]; if b >= 0x80 { return nil }; if b != 0x20 && !(b >= 0x09 && b <= 0x0D) { break }; s += 1 }
            while e > s { let b = buf[e - 1]; if b >= 0x80 { return nil }; if b != 0x20 && !(b >= 0x09 && b <= 0x0D) { break }; e -= 1 }
            let len = e - s
            if len == 0 { return .terminal }
            if len == 8 && eqFold(buf, s, "terminal") { return .terminal }
            if len == 7 && eqFold(buf, s, "browser") { return .browser }
            if len == 5 && eqFold(buf, s, "chief") { return .chief }
            return nil
        } ?? nil
        if let fast { return fast }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "", "terminal": return .terminal
        case "browser": return .browser
        case "chief": return .chief
        default: return .unknown(lowered)
        }
    }

    @inline(__always)
    private static func eqFold(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ lower: StaticString) -> Bool {
        lower.withUTF8Buffer { lit in
            for i in 0..<lit.count {
                let b = buf[start + i]
                if b >= 0x80 { return false }
                let folded = (b &- 0x41) < 26 ? (b | 0x20) : b
                if folded != lit[i] { return false }
            }
            return true
        }
    }

    private static func trimmed(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let fast: String? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            var s = 0; var e = buf.count
            while s < e { let b = buf[s]; if b >= 0x80 { return nil }; if b != 0x20 && !(b >= 0x09 && b <= 0x0D) { break }; s += 1 }
            while e > s { let b = buf[e - 1]; if b >= 0x80 { return nil }; if b != 0x20 && !(b >= 0x09 && b <= 0x0D) { break }; e -= 1 }
            if s == 0 && e == buf.count { return text }
            if s == e { return "" }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
        } ?? nil
        return fast ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
