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
        var seen: Set<String> = []
        for (index, entry) in list.enumerated() {
            guard let fields = entry as? [String: Any] else { throw Failure(reason: "control \(index + 1) is not an object") }
            let id = trimmed(fields["id"]) ?? ""
            guard !id.isEmpty else { throw Failure(reason: "control \(index + 1) has a blank id") }
            guard seen.insert(id).inserted else { throw Failure(reason: "two controls are named \(id)") }
            let kind: Kind
            switch trimmed(fields["type"])?.lowercased() ?? "terminal" {
            case "", "terminal":
                guard let command = trimmed(fields["command"]), !command.isEmpty else {
                    throw Failure(reason: "control \(id) has no command")
                }
                kind = .terminal(command: command)
            case "browser":
                guard let url = trimmed(fields["url"]), !url.isEmpty else { throw Failure(reason: "control \(id) has no url") }
                kind = .browser(url: url)
            case "chief":
                continue
            case let other:
                throw Failure(reason: "control \(id) has type \(other): terminal or browser")
            }
            var env: [String: String] = [:]
            if let values = fields["env"] as? [String: Any] {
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
        let heights = controls.compactMap(\.height)
        let fallback = heights.isEmpty ? 1 : heights.reduce(0, +) / Double(heights.count)
        return controls.map { control in
            let weight = control.height ?? fallback
            switch control.kind {
            case .terminal(let command):
                let defaults = [Self.controlIDKey: control.id, Self.controlTitleKey: control.title]
                let env = defaults
                    .merging(control.env) { _, own in own }
                    .merging([Self.commandKey: command]) { _, command in command }
                return Pane(kind: control.kind, directory: Self.directory(control.cwd, home: home), env: env, weight: weight)
            case .browser:
                return Pane(kind: control.kind, directory: home, env: [:], weight: weight)
            }
        }
    }

    /// The split ratios of a column whose panes are split off one under another (each split keeps the pane above
    /// as its first half): split k gives its first pane `weights[k]` of what is left from k down. Empty for one pane.
    public static func ratios(_ weights: [Double]) -> [Double] {
        guard weights.count > 1 else { return [] }
        return weights.indices.dropLast().map { index in
            let rest = weights[index...].reduce(0, +)
            return rest > 0 ? weights[index] / rest : 1 / Double(weights.count - index)
        }
    }

    /// A control's folder: `cwd` resolved against `home`.
    public static func directory(_ cwd: String?, home: String) -> String {
        guard let cwd, !cwd.isEmpty, cwd != "." else { return home }
        if cwd.hasPrefix("/") { return cwd }
        if cwd == "~" { return home }
        if cwd.hasPrefix("~/") { return (home as NSString).appendingPathComponent(String(cwd.dropFirst(2))) }
        return (home as NSString).appendingPathComponent(cwd)
    }

    private static func trimmed(_ value: Any?) -> String? {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
