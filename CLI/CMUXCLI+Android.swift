import Foundation

/// `cmux android …`: open, inspect and drive Android Emulator panes.
extension CMUXCLI {
    func androidSubcommandUsage() -> String {
        String(
            localized: "cli.android.usage",
            defaultValue: """
            Usage: cmux android <subcommand> [args] [--surface <id|ref|index>]

            Subcommands:
              list                                List AVDs, running emulators and Android panes
              open [avd] [--tab] [--focus]        Open an Android Emulator pane beside the current one
              context                             Print the selected pane's device, size and status
              tap <x> <y> | --text <label>        Tap a point, or the element whose text/description
                                                  matches <label>; prints the element that was hit
              long-press <x> <y> [ms]             Press and hold (default 800 ms)
              swipe <x1> <y1> <x2> <y2> [ms]      Swipe between two points (default 300 ms)
              type <text>                         Type text into the focused field
              key <name>                          back, home, recents, power, enter, backspace,
                                                  tab, escape, volume-up, volume-down, arrow-*
              screenshot [--out <path>]           Save a full-resolution PNG once the screen settles
                                                  (--no-settle captures immediately)
              ui [--xml|--json]                   One line per element: label, type, id, flags, center
                                                  and bounds (--xml raw uiautomator, --json structured)
              foreground                          Print the foreground activity
              install <apk>                       Install or replace an APK
              stop                                Detach, or shut down an emulator the pane booted

            Coordinates are device pixels, the same space as the `bounds` in `cmux android ui`.

            Examples:
              cmux android open Pixel_10_Pro
              cmux android ui
              cmux android tap --text "Sign in"
              cmux android tap 640 1400
              cmux android screenshot --out phone.png
            """
        )
    }

    func runAndroidNamespace(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        guard let subcommand = commandArgs.first?.lowercased(), subcommand != "help", subcommand != "--help" else {
            print(androidSubcommandUsage())
            return
        }
        guard let parsed = Self.parseAndroidArguments(subcommand: subcommand, Array(commandArgs.dropFirst())) else {
            throw CLIError(message: androidSubcommandUsage())
        }
        let positionals = parsed.positionals
        var params = try androidRoutingParams(
            surface: parsed.options["--surface"],
            client: client,
            windowOverride: windowOverride
        )

        func number(_ index: Int) throws -> Double {
            guard index < positionals.count, let value = Double(positionals[index]), value.isFinite,
                  (0...100_000).contains(value) else {
                throw CLIError(message: androidSubcommandUsage())
            }
            return value
        }

        func absolutePath(_ path: String) -> String {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path
        }

        let method: String
        var timeout: TimeInterval = 30
        switch subcommand {
        case "list", "ls":
            method = "android.list"
        case "open", "new":
            if let avd = positionals.first { params["avd"] = avd }
            if parsed.switches.contains("--tab") { params["tab"] = true }
            if parsed.switches.contains("--focus") { params["focus"] = true }
            method = "android.open"
        case "context", "status":
            method = "android.context"
        case "tap":
            if let text = parsed.options["--text"] {
                params["text"] = text
            } else {
                params["x"] = try number(0)
                params["y"] = try number(1)
            }
            if parsed.switches.contains("--no-describe") { params["describe"] = false }
            method = "android.tap"
        case "long-press", "longpress":
            params["x"] = try number(0)
            params["y"] = try number(1)
            if positionals.count > 2 { params["duration_ms"] = Int(try number(2)) }
            method = "android.long_press"
        case "swipe":
            params["x1"] = try number(0)
            params["y1"] = try number(1)
            params["x2"] = try number(2)
            params["y2"] = try number(3)
            if positionals.count > 4 { params["duration_ms"] = Int(try number(4)) }
            method = "android.swipe"
        case "type":
            let text = positionals.joined(separator: " ")
            guard !text.isEmpty else { throw CLIError(message: androidSubcommandUsage()) }
            params["text"] = text
            method = "android.type"
        case "key", "press":
            params["key"] = positionals[0]
            method = "android.key"
        case "back", "home", "recents":
            params["key"] = subcommand
            method = "android.key"
        case "screenshot":
            if parsed.switches.contains("--no-settle") { params["settle"] = false }
            if let out = parsed.options["--out"] ?? positionals.first {
                params["path"] = absolutePath(out)
            }
            method = "android.screenshot"
        case "ui", "tree", "accessibility":
            if parsed.switches.contains("--xml") { params["format"] = "xml" }
            if parsed.switches.contains("--json") || jsonOutput { params["format"] = "json" }
            if parsed.switches.contains("--no-settle") { params["settle"] = false }
            method = "android.ui"
        case "foreground":
            method = "android.foreground"
        case "install":
            params["apk"] = absolutePath(positionals[0])
            method = "android.install"
            timeout = 320
        case "stop":
            method = "android.stop"
        default:
            throw CLIError(message: androidSubcommandUsage())
        }

        let payload = try client.sendV2(method: method, params: params, responseTimeout: timeout)
        printAndroidResult(payload, method: method, jsonOutput: jsonOutput, idFormat: idFormat)
    }

    private func printAndroidResult(_ payload: [String: Any], method: String, jsonOutput: Bool, idFormat: CLIIDFormat) {
        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
            return
        }
        switch method {
        case "android.ui":
            if let elements = payload["elements"] {
                print(jsonString(elements))
            } else {
                print(payload["text"] as? String ?? payload["xml"] as? String ?? "")
            }
        case "android.tap":
            let x = payload["x"].map { "\($0)" } ?? "?"
            let y = payload["y"].map { "\($0)" } ?? "?"
            if let element = payload["element"] as? [String: Any] {
                let label = [element["text"], element["content_desc"]].compactMap { $0 as? String }.first { !$0.isEmpty }
                let kind = (element["class"] as? String)?.split(separator: ".").last.map(String.init) ?? "element"
                let matches = (payload["matches"] as? Int).map { $0 > 1 ? " (best of \($0) matches)" : "" } ?? ""
                print("tapped \(x),\(y) on \(label.map { "\"\($0)\" " } ?? "")\(kind)\(matches)")
            } else {
                print("tapped \(x),\(y)")
            }
        case "android.screenshot":
            print(payload["path"] as? String ?? "")
        case "android.foreground":
            print(payload["activity"] as? String ?? "")
        case "android.install":
            print((payload["output"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        case "android.open":
            print(payload["surface_ref"] as? String ?? payload["surface_id"] as? String ?? "OK")
        case "android.list", "android.context":
            print(jsonString(formatIDs(payload, mode: idFormat)))
        default:
            print("OK")
        }
    }

    struct AndroidArguments: Equatable {
        var options: [String: String] = [:]
        var switches: Set<String> = []
        var positionals: [String] = []
    }

    /// Parses one subcommand's arguments left to right, so an option's value is never read as
    /// a flag (`--text=--surface`) and switches may come before or after operands. Everything
    /// after `--` is an operand. Returns nil for an unknown flag, a missing or blank value, or
    /// the wrong number of operands, so a typo never runs a partial action.
    static func parseAndroidArguments(subcommand: String, _ arguments: [String]) -> AndroidArguments? {
        let valueOptions: Set<String>
        let switches: Set<String>
        let arity: ClosedRange<Int>
        switch subcommand {
        case "open", "new": (valueOptions, switches, arity) = (["--surface"], ["--tab", "--focus"], 0...1)
        case "tap": (valueOptions, switches, arity) = (["--surface", "--text"], ["--no-describe"], 2...2)
        case "long-press", "longpress": (valueOptions, switches, arity) = (["--surface"], [], 2...3)
        case "swipe": (valueOptions, switches, arity) = (["--surface"], [], 4...5)
        case "type": (valueOptions, switches, arity) = (["--surface"], [], 1...Int.max)
        case "key", "press", "install": (valueOptions, switches, arity) = (["--surface"], [], 1...1)
        case "screenshot": (valueOptions, switches, arity) = (["--surface", "--out"], ["--no-settle"], 0...1)
        case "ui", "tree", "accessibility":
            (valueOptions, switches, arity) = (["--surface"], ["--xml", "--json", "--no-settle"], 0...0)
        default: (valueOptions, switches, arity) = (["--surface"], [], 0...0)
        }
        var parsed = AndroidArguments()
        var index = 0
        while index < arguments.count {
            var argument = arguments[index]
            index += 1
            if argument == "--" {
                parsed.positionals += arguments[index...]
                break
            }
            guard argument.hasPrefix("--") else {
                parsed.positionals.append(argument)
                continue
            }
            var inlineValue: String?
            if let equals = argument.firstIndex(of: "=") {
                inlineValue = String(argument[argument.index(after: equals)...])
                argument = String(argument[..<equals])
            }
            if valueOptions.contains(argument) {
                let value: String
                if let inlineValue {
                    value = inlineValue
                } else {
                    guard index < arguments.count else { return nil }
                    value = arguments[index]
                    index += 1
                }
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      parsed.options[argument] == nil else { return nil }
                parsed.options[argument] = value
            } else if switches.contains(argument), inlineValue == nil {
                parsed.switches.insert(argument)
            } else {
                return nil
            }
        }
        // `tap --text <label>` and `screenshot --out <path>` replace their operands.
        var accepted = arity
        if subcommand == "tap", parsed.options["--text"] != nil { accepted = 0...0 }
        if subcommand == "screenshot", parsed.options["--out"] != nil { accepted = 0...0 }
        return accepted.contains(parsed.positionals.count) ? parsed : nil
    }

    private func androidRoutingParams(
        surface: String?,
        client: SocketClient,
        windowOverride: String?
    ) throws -> [String: Any] {
        let window = try normalizeWindowHandle(windowOverride, client: client)
        let workspace = try normalizeWorkspaceHandle(
            Self.callerWorkspaceForSurfaceHandle(surface, windowRaw: window),
            client: client,
            windowHandle: window
        )
        let normalizedSurface = try normalizeSurfaceHandle(
            surface,
            client: client,
            workspaceHandle: workspace,
            windowHandle: window
        )
        var params: [String: Any] = [:]
        if let window { params["window_id"] = window }
        if let workspace { params["workspace_id"] = workspace }
        if let normalizedSurface { params["surface_id"] = normalizedSurface }
        if params.isEmpty,
           let workspaceID = ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !workspaceID.isEmpty {
            params["workspace_id"] = workspaceID
        }
        return params
    }
}
