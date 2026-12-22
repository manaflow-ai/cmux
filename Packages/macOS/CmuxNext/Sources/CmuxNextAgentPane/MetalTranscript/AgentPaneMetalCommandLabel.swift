import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// What a shell call's row says (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`): the React pane's words for it
/// (`conversation/commandActions.ts` `commandSaid`, CommandRow.tsx), in its English strings (`command.*`).
///
/// The author's description first; a shell read of files is "Read <file>"; a finished command a table names says
/// what it did ("Ran tests with cargo", "Checked git status"); anything else, or a failed one, "Ran <command>".
/// A subset of the pane's table: its programs' common forms, setup steps (`cd x &&`), env assignments and
/// pass-through pipe stages (`| tail`, `| head`, `| grep`). Pipelines, scripts and the pane's own command rules
/// (`commandSummary`) read as "Ran <command>".
nonisolated enum AgentPaneMetalCommandLabel {
    static func said(command: String, description: String?, succeeded: Bool) -> String {
        if let description = description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            return description
        }
        let line = main(command)
        let words = line.map { $0.split(separator: " ").map(unquote) }
        if let words, let read = reads(words) { return read }
        if succeeded, let words, let action = Self.action(words) { return action }
        return "Ran " + (line?.trimmingCharacters(in: .whitespaces) ?? wholeLine(command))
    }

    /// A shell call's (`kind: execute`) marked title (``MacAgentPaneMarks/shell(_:)``): its command, then its words.
    static func title(_ call: [String: Any], status: TranscriptItem.Status) -> String? {
        let input = call["rawInput"] as? [String: Any]
        guard call["kind"] as? String == "execute", let command = Self.command(input?["command"]) else { return nil }
        // A live command is its line (commandActions.ts `commandLine`): more than one step reads as its first line.
        let words = status == .running ? (main(command) == nil ? wholeLine(command) : command)
            : said(command: command, description: input?["description"] as? String, succeeded: status == .completed)
        return "Run `\(command)`" + MacAgentPaneMarks.field + words
    }

    /// The command line a shell call ran (toolItems.ts `shellCommand`): a string, or an argv whose `sh -c` script
    /// shows as the script.
    static func command(_ command: Any?) -> String? {
        if let command = command as? String { return command }
        guard let argv = command as? [String], let program = argv.first else { return nil }
        if argv.count == 3, ["sh", "bash", "zsh", "dash", "fish"].contains((program as NSString).lastPathComponent),
           argv[1] == "-c" || argv[1] == "-lc" { return argv[2] }
        return argv.map { $0.range(of: #"^[\w@%+=:,./-]+$"#, options: .regularExpression) != nil ? $0
            : "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    /// The step that names the command: after setup steps (`cd`, `export`, `source`), its first pipe stage when the
    /// later ones only trim; nil when there is no one step (`;`, `||`, a later `&&` that is not setup).
    private static func main(_ command: String) -> String? {
        // A line break ends a step as `&&` does (a backslash before it continues the line).
        let steps = command.replacingOccurrences(of: "\\\n", with: " ").split(separator: "\n")
            .flatMap { $0.components(separatedBy: "&&") }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let last = steps.last, !command.contains(";"), !command.contains("||"),
              steps.dropLast().allSatisfy({ ["cd", "export", "source", "."].contains($0.split(separator: " ").first ?? "") })
        else { return nil }
        let stages = last.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = stages.first, stages.dropFirst().allSatisfy({ stage in
            let program = stage.split(separator: " ").first.map(String.init) ?? ""
            return ["tail", "head", "grep", "rg", "sort", "uniq", "wc", "cat", "less"].contains(program)
                && !stage.contains("-f")
        }) else { return nil }
        // Env assignments before the program (`RUST_LOG=debug cargo test`).
        return first.split(separator: " ").drop { $0.contains("=") && !$0.hasPrefix("-") }.joined(separator: " ")
    }

    /// A multi-step line as a row draws it (commandActions.ts `wholeLine`): its first line only, without leading
    /// `cd <folder> &&` steps, cut where a heredoc's marker starts (its body never shows), whitespace one space, and
    /// "…" when lines or a heredoc follow. The row's one line takes an ellipsis where it overflows.
    static func wholeLine(_ command: String) -> String {
        let lines = withoutFolder(command).trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        let first = lines.first ?? ""
        let marker = first.range(of: #"(?<!<)<<-?(?!<)\s*['"]?[A-Za-z_]+"#, options: .regularExpression)
        let line = (marker.map { String(first[..<$0.lowerBound]) } ?? first)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let more = marker != nil || lines.dropFirst().contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return more ? line + "\u{2026}" : line
    }

    /// `command` without its leading `cd <plain folder> &&` steps (commandFolder.ts), unless nothing else is left or
    /// the folder is `~`, `.`, `..` or `-`.
    private static func withoutFolder(_ command: String) -> String {
        let cd = #"^\s*cd\s+("[^"$`\\]+"|'[^']+'|[\w./~@+:,-]+)\s*&&\s*"#
        var rest = Substring(command), folder: String?
        while let match = rest.range(of: cd, options: .regularExpression) {
            let step = rest[match].trimmingCharacters(in: .whitespaces).dropFirst(2).trimmingCharacters(in: .whitespaces)
            let dir = String(step.dropLast(2)).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            folder = dir.split(separator: "/").last.map(String.init)
            rest = rest[match.upperBound...]
        }
        guard let folder, !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !["~", ".", "..", "-"].contains(folder) else { return command }
        return String(rest)
    }

    private static func unquote(_ word: Substring) -> String {
        var word = String(word)
        if word.count >= 2, let first = word.first, first == word.last, first == "\"" || first == "'" {
            word = String(word.dropFirst().dropLast())
        }
        return word
    }

    private static func base(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// Words after `skip` that are not flags or the values of `valued` flags.
    private static func positional(_ args: ArraySlice<String>, valued: Set<String> = []) -> [String] {
        var out: [String] = [], skip = false
        for arg in args {
            if skip { skip = false; continue }
            if valued.contains(arg) { skip = true; continue }
            if arg.hasPrefix("-") { continue }
            out.append(arg)
        }
        return out
    }

    /// A shell read of files (CommandRow.tsx `readPath`, commandActions.ts `readFiles`).
    private static func reads(_ words: [String]) -> String? {
        guard let program = words.first.map(base) else { return nil }
        let args = words.dropFirst()
        let files: [String]
        switch program {
        case "cat", "nl", "bat": files = positional(args)
        case "head", "tail" where !args.contains("-f"): files = positional(args, valued: ["-n", "-c"])
        case "sed" where args.first == "-n": files = Array(positional(args).dropFirst())
        default: return nil
        }
        let named = files.filter { $0 != "-" }
        switch named.count {
        case 0: return nil
        case 1: return "Read " + base(named[0])
        default: return "Read \(named.count) files (\(named.map(base).joined(separator: ", ")))"
        }
    }

    private static func action(_ words: [String]) -> String? {
        guard let program = words.first.map(base) else { return nil }
        let args = words.dropFirst()
        switch program {
        case "cargo":
            switch args.first {
            case "build", "b": return "Built with cargo"
            case "test", "t", "nextest": return tested("cargo", args.dropFirst())
            case "install", "add", "fetch": return "Installed packages with cargo"
            default: return nil
            }
        case "npm", "pnpm", "yarn", "bun":
            let rest = args.dropFirst()
            switch args.first {
            case nil, "install", "i", "add", "ci": return "Installed packages with \(program)"
            case "test", "t": return tested(program, rest)
            case "build": return "Built with \(program)"
            case "run" where rest.first == "build": return "Built with \(program)"
            case "run" where rest.first == "test": return tested(program, rest.dropFirst())
            default: return nil
            }
        case "pytest", "vitest", "jest": return tested(program, args)
        case "python", "python3":
            return args.first == "-m" && args.dropFirst().first == "pytest" ? "Ran tests with pytest" : nil
        case "rg" where args.contains("--files"): return "Listed files"
        case "rg", "grep":
            let valued: Set<String> = ["-g", "--glob", "-t", "--type", "-A", "-B", "-C", "-m", "--max-count", "--include",
                                       "--exclude", "-d", "--max-depth"]
            if let index = args.firstIndex(where: { $0 == "-e" || $0 == "--regexp" }), index + 1 < args.endIndex {
                return "Searched for \u{201C}\(args[index + 1])\u{201D}"
            }
            return positional(args, valued: valued).first.map { "Searched for \u{201C}\($0)\u{201D}" }
        case "ls", "eza", "tree", "find", "fd":
            return positional(args).first.map { "Listed \($0)" } ?? "Listed files"
        case "mkdir": return positional(args).first.map { "Created folder \($0)" }
        case "rm": return positional(args).first.map { "Removed \($0)" }
        case "mv", "cp":
            let paths = positional(args)
            guard paths.count == 2 else { return nil }
            return "\(program == "mv" ? "Moved" : "Copied") \(base(paths[0])) to \(base(paths[1]))"
        case "curl", "wget":
            return args.first { $0.hasPrefix("http://") || $0.hasPrefix("https://") }.map { "Fetched \($0)" }
        case "git": return git(args)
        case "gh": return gh(Array(args))
        default: return nil
        }
    }

    /// `command.tested`, or `command.testedFile` when a positional names a file.
    private static func tested(_ tool: String, _ args: ArraySlice<String>) -> String {
        let file = positional(args, valued: ["-t", "--test-name-pattern", "--timeout", "-p", "--package"])
            .first { $0.range(of: #"\.\w+$"#, options: .regularExpression) != nil }
        return file.map { "Ran tests in \(base($0))" } ?? "Ran tests with \(tool)"
    }

    private static func git(_ all: ArraySlice<String>) -> String? {
        var args = all
        while let first = args.first, first == "-C" || first == "-c" { args = args.dropFirst(2) }
        let sub = args.first, rest = args.dropFirst(), named = positional(rest, valued: ["-m", "--message"])
        switch sub {
        case "status": return "Checked git status"
        case "diff": return "Viewed the diff"
        case "log": return "Read git history"
        case "add":
            if rest.contains("-A") || rest.contains("--all") || named == ["."] { return "Staged all changes" }
            return named.isEmpty ? nil : "Staged \(named.joined(separator: ", "))"
        case "commit":
            if let index = rest.firstIndex(where: { $0 == "-m" || $0 == "--message" }), index + 1 < rest.endIndex {
                return "Committed \u{201C}\(rest[index + 1])\u{201D}"
            }
            return "Committed changes"
        case "push": return "Pushed commits"
        case "pull": return "Pulled changes"
        case "fetch": return "Fetched the latest commits"
        case "show": return named.first.map { "Viewed \($0)" }
        case "switch", "checkout":
            if rest.contains("-c") || rest.contains("-b") { return named.first.map { "Created branch \($0)" } }
            return named.count == 1 ? "Switched to \(named[0])" : nil
        case "merge": return named.first.map { "Merged \($0)" }
        case "rebase": return named.first.map { "Rebased onto \($0)" }
        case "branch": return rest.isEmpty ? "Listed branches" : nil
        default: return nil
        }
    }

    private static func gh(_ args: [String]) -> String? {
        guard args.count >= 2 else { return nil }
        let target = positional(args.dropFirst(2), valued: ["-R", "--repo", "--json", "-q", "--jq"]).first
        let number = target.map { $0.allSatisfy(\.isNumber) ? "#" + $0 : $0 }
        switch (args[0], args[1]) {
        case ("pr", "view"): return number.map { "Viewed PR \($0)" }
        case ("pr", "list"): return "Listed pull requests"
        case ("pr", "checks"): return number.map { "Checked CI on PR \($0)" }
        case ("pr", "diff"): return number.map { "Viewed the diff of PR \($0)" }
        case ("pr", "create"): return "Opened a pull request"
        case ("issue", "view"): return number.map { "Viewed issue \($0)" }
        case ("issue", "list"): return "Listed issues"
        case ("run", "view"): return target.map { "Viewed run \($0)" }
        case ("run", "list"): return "Listed workflow runs"
        default: return nil
        }
    }
}
