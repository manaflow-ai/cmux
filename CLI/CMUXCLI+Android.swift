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
        var arguments = Array(commandArgs.dropFirst())
        // Everything after `--` is literal text (e.g. `type -- --surface`), never a flag.
        var literal: [String] = []
        if let separator = arguments.firstIndex(of: "--") {
            literal = Array(arguments[(separator + 1)...])
            arguments.removeSubrange(separator...)
        }
        arguments = Self.expandInlineAndroidOptions(arguments)
        try validateAndroidFlags(subcommand: subcommand, arguments: arguments)
        let surface = try takeAndroidOption("--surface", from: &arguments)
        var params = try androidRoutingParams(surface: surface, client: client, windowOverride: windowOverride)

        func number(_ index: Int) throws -> Double {
            guard index < arguments.count, let value = Double(arguments[index]), value.isFinite,
                  (0...100_000).contains(value) else {
                throw CLIError(message: androidSubcommandUsage())
            }
            return value
        }

        let method: String
        var timeout: TimeInterval = 30
        switch subcommand {
        case "list", "ls":
            method = "android.list"
        case "open", "new":
            if let avd = arguments.first(where: { !$0.hasPrefix("--") }) { params["avd"] = avd }
            if arguments.contains("--tab") { params["tab"] = true }
            if arguments.contains("--focus") { params["focus"] = true }
            method = "android.open"
        case "context", "status":
            method = "android.context"
        case "tap":
            if let text = try takeAndroidOption("--text", from: &arguments) {
                params["text"] = text
            } else {
                params["x"] = try number(0)
                params["y"] = try number(1)
            }
            if arguments.contains("--no-describe") { params["describe"] = false }
            method = "android.tap"
        case "long-press", "longpress":
            params["x"] = try number(0)
            params["y"] = try number(1)
            if arguments.count > 2 { params["duration_ms"] = Int(try number(2)) }
            method = "android.long_press"
        case "swipe":
            params["x1"] = try number(0)
            params["y1"] = try number(1)
            params["x2"] = try number(2)
            params["y2"] = try number(3)
            if arguments.count > 4 { params["duration_ms"] = Int(try number(4)) }
            method = "android.swipe"
        case "type":
            let text = (arguments + literal).joined(separator: " ")
            guard !text.isEmpty else { throw CLIError(message: androidSubcommandUsage()) }
            params["text"] = text
            method = "android.type"
        case "key", "press":
            guard let key = arguments.first else { throw CLIError(message: androidSubcommandUsage()) }
            params["key"] = key
            method = "android.key"
        case "back", "home", "recents":
            params["key"] = subcommand
            method = "android.key"
        case "screenshot":
            if arguments.contains("--no-settle") {
                params["settle"] = false
                arguments.removeAll { $0 == "--no-settle" }
            }
            if let out = try takeAndroidOption("--out", from: &arguments) ?? arguments.first {
                params["path"] = URL(fileURLWithPath: (out as NSString).expandingTildeInPath,
                                     relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path
            }
            method = "android.screenshot"
        case "ui", "tree", "accessibility":
            if arguments.contains("--xml") { params["format"] = "xml" }
            if arguments.contains("--json") || jsonOutput { params["format"] = "json" }
            if arguments.contains("--no-settle") { params["settle"] = false }
            method = "android.ui"
        case "foreground":
            method = "android.foreground"
        case "install":
            guard let apk = arguments.first else { throw CLIError(message: androidSubcommandUsage()) }
            params["apk"] = URL(fileURLWithPath: (apk as NSString).expandingTildeInPath,
                                relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path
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

    /// `--surface=surface:2` → `--surface`, `surface:2`, for the options that take a value.
    private static func expandInlineAndroidOptions(_ arguments: [String]) -> [String] {
        let valueOptions = ["--surface", "--text", "--out"]
        return arguments.flatMap { argument -> [String] in
            for option in valueOptions where argument.hasPrefix(option + "=") {
                return [option, String(argument.dropFirst(option.count + 1))]
            }
            return [argument]
        }
    }

    /// Rejects unknown flags and stray positionals so a typo never runs a partial action.
    private func validateAndroidFlags(subcommand: String, arguments: [String]) throws {
        let allowed: Set<String>
        var takesNoPositionals = false
        switch subcommand {
        case "open", "new": allowed = ["--surface", "--tab", "--focus"]
        case "tap": allowed = ["--surface", "--text", "--no-describe"]
        case "screenshot": allowed = ["--surface", "--out", "--no-settle"]
        case "ui", "tree", "accessibility": allowed = ["--surface", "--xml", "--json", "--no-settle"]
        case "list", "ls", "context", "status", "foreground", "stop", "back", "home", "recents":
            allowed = ["--surface"]
            takesNoPositionals = true
        default: allowed = ["--surface"]
        }
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("--") {
                guard allowed.contains(argument) else { throw CLIError(message: androidSubcommandUsage()) }
                if ["--surface", "--text", "--out"].contains(argument) { index += 1 }
            } else if takesNoPositionals {
                throw CLIError(message: androidSubcommandUsage())
            }
            index += 1
        }
    }

    private func takeAndroidOption(_ name: String, from arguments: inout [String]) throws -> String? {
        guard let index = arguments.firstIndex(of: name) else { return nil }
        guard index + 1 < arguments.count else { throw CLIError(message: androidSubcommandUsage()) }
        let value = arguments[index + 1]
        arguments.removeSubrange(index...(index + 1))
        return value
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
