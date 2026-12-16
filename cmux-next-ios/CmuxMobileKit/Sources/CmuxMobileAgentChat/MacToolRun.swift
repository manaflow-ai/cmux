import Foundation

/// A run of tool calls as the Mac's agent pane groups and names it, so the phone draws the same
/// lines (Aziz, 2026-12-03: what the iPhone chat shows "must be in full parity with mac").
/// A mirror of webviews `acpmux/conversation/toolGroups.ts` (`toolGroups`, `toolGroupLabel`,
/// `runStretches`), `toolRunSummary.ts` and `commandActions.ts` (`commandAction`,
/// `commandGroupSaid`), at the Normal detail the pane opens with (no thoughts). The parity test
/// (`ChatDisplayPlanParityTests`) holds it to the Mac's display plans of the same transcripts.
enum MacToolRun {
    enum Kind: Equatable, Sendable { case commands, reads, edits, searches }

    /// One entry of a run (`ToolGroup`): a call on its own line, a group of one kind, or calls to
    /// one MCP tool.
    enum Group: Equatable, Sendable {
        case item(ACPToolCall)
        case group(Kind, [ACPToolCall])
        case mcp([ACPToolCall])

        var calls: [ACPToolCall] {
            switch self {
            case .item(let call): [call]
            case .group(_, let calls), .mcp(let calls): calls
            }
        }
    }

    // MARK: Groups

    /// `toolGroupKind`: by what the call did. A finished shell read of one file is a read.
    static func kind(_ call: ACPToolCall) -> Kind? {
        switch call.kind {
        case .execute:
            guard let command = call.command else { return nil }
            return !call.isRunning && !call.isFailed && singleFileRead(command) != nil ? .reads : .commands
        case .read: return .reads
        case .edit, .delete, .move, .fileChange: return call.status == .pending ? nil : .edits
        case .search: return .searches
        default: return nil
        }
    }

    /// The MCP server and tool a call names (Claude's `mcp__server__tool` title), else nil.
    static func mcpKey(_ call: ACPToolCall) -> String? {
        let title = call.title.trimmingCharacters(in: .whitespaces)
        let bare = title.hasPrefix("Run ") ? String(title.dropFirst(4)) : title
        guard bare.hasPrefix("mcp__"), let split = bare.dropFirst(5).range(of: "__") else { return nil }
        let rest = bare.dropFirst(5)
        let server = rest[..<split.lowerBound]
        let tool = rest[split.upperBound...].prefix { !$0.isWhitespace }
        guard !server.isEmpty, !tool.isEmpty else { return nil }
        return "\(server)\u{0}\(tool)"
    }

    /// `toolGroups` over a run's calls (thoughts are not drawn at Normal): consecutive calls of one
    /// kind gather; reads never gather; commands and searches from two calls; edits from two, or
    /// one with a diff; calls to one MCP tool gather from one.
    static func groups(_ calls: [ACPToolCall]) -> [Group] {
        var out: [Group] = []
        var run: (kind: Kind, calls: [ACPToolCall])?
        var mcp: (key: String, calls: [ACPToolCall])?
        func close() {
            if let open = mcp { out.append(.mcp(open.calls)) }
            mcp = nil
            if let open = run {
                if open.kind == .reads {
                    out += open.calls.map(Group.item)
                } else if open.calls.count >= 2 || (open.kind == .edits && !open.calls[0].diffs.isEmpty) {
                    out.append(.group(open.kind, open.calls))
                } else {
                    out += open.calls.map(Group.item)
                }
            }
            run = nil
        }
        for call in calls {
            if let key = mcpKey(call) {
                if mcp?.key == key { mcp?.calls.append(call); continue }
                close()
                mcp = (key, [call])
                continue
            }
            let callKind = Self.kind(call)
            if let callKind, run?.kind == callKind {
                run?.calls.append(call)
                continue
            }
            close()
            if let callKind { run = (callKind, [call]) } else { out.append(.item(call)) }
        }
        close()
        return out
    }

    /// `runStretches` inside an opened "Worked for": a stretch of more than one group holding two
    /// calls or more folds under one summary line.
    static func folds(_ groups: [Group]) -> Bool {
        groups.count > 1 && groups.reduce(0) { $0 + $1.calls.count } >= 2
    }

    /// The line a run of calls draws: one group's own label, or the folded stretch's summary.
    static func label(_ calls: [ACPToolCall]) -> String {
        let groups = groups(calls)
        if groups.count == 1, let only = groups.first {
            switch only {
            case .group(let kind, let calls): return groupLabel(kind, calls)
            case .mcp(let calls) where calls.count > 1: return summary(calls)
            default: break
            }
        }
        return summary(calls)
    }

    /// `toolGroupLabel`.
    static func groupLabel(_ kind: Kind, _ calls: [ACPToolCall]) -> String {
        let running = calls.contains(where: \.isRunning)
        switch kind {
        case .commands:
            if let said = commandGroupSaid(calls) { return said }
            return running ? "Running \(calls.count) commands" : "Ran \(calls.count) commands"
        case .reads:
            let n = readCount(calls)
            return n == 1
                ? String(localized: "mobile.agentChat.tools.read.one", defaultValue: "Read 1 file", bundle: .module)
                : String(localized: "mobile.agentChat.tools.read.other", defaultValue: "Read \(n) files", bundle: .module)
        case .searches:
            return "Ran \(calls.count) searches"
        case .edits:
            var files: [String] = []
            for call in calls { for diff in call.diffs where !files.contains(diff.path) { files.append(diff.path) } }
            let n = files.count + calls.filter { $0.diffs.isEmpty }.count
            return n == 1 && files.count == 1 ? "Edited \(baseName(files[0]))" : "Edited \(n) files"
        }
    }

    private static func readCount(_ calls: [ACPToolCall]) -> Int {
        var paths = Set<String>()
        var unnamed = 0
        for call in calls {
            if call.locations.isEmpty { unnamed += 1 }
            for location in call.locations { paths.insert(location.path) }
        }
        return paths.count + unnamed
    }

    // MARK: Run summary (toolRunSummary.ts)

    private enum Category: Int { case used, edited, read, searched, web, ran }

    private static func category(_ call: ACPToolCall) -> Category {
        if mcpKey(call) != nil { return .used }
        switch call.kind {
        case .edit, .delete, .move, .fileChange: return .edited
        case .read: return .read
        case .search: return .searched
        case .fetch: return .web
        case .execute: return .ran
        default: return .used
        }
    }

    private static func priority(_ category: Category) -> Int {
        switch category {
        case .ran, .edited: 0
        case .used: 2
        default: 1
        }
    }

    /// "Ran 3 commands and edited a file", "Read 2 files, ran a command, and performed 2 other actions".
    static func summary(_ calls: [ACPToolCall]) -> String {
        var order: [Category] = []
        for call in calls where !order.contains(category(call)) { order.append(category(call)) }
        let picked = order.enumerated()
            .sorted { (priority($0.element), $0.offset) < (priority($1.element), $1.offset) }
            .prefix(2)
            .sorted { $0.offset < $1.offset }
            .map(\.element)
        var parts = picked.map { phrase($0, calls) }
        let rest = calls.count - picked.reduce(0) { n, picked in n + calls.filter { category($0) == picked }.count }
        if rest > 0 { parts.append(String(localized: "mobile.agentChat.toolRun.otherActions", defaultValue: "performed \(rest) other actions", bundle: .module)) }
        // The Mac's own joiners (toolRun.and, .separator, .serialAnd): "A and B", "A, B, and C",
        // in German "A und B", "A, B und C".
        let text = parts.count < 3
            ? parts.joined(separator: String(localized: "mobile.agentChat.toolRun.and", defaultValue: " and ", bundle: .module))
            : parts.dropLast().joined(separator: String(localized: "mobile.agentChat.toolRun.separator", defaultValue: ", ", bundle: .module)) + String(localized: "mobile.agentChat.toolRun.serialAnd", defaultValue: ", and ", bundle: .module) + (parts.last ?? "")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private static func phrase(_ category: Category, _ calls: [ACPToolCall]) -> String {
        let mine = calls.filter { self.category($0) == category }
        switch category {
        case .used: return mine.count == 1 ? String(localized: "mobile.agentChat.toolRun.used.one", defaultValue: "used a tool", bundle: .module) : String(localized: "mobile.agentChat.toolRun.used.other", defaultValue: "used \(mine.count) tools", bundle: .module)
        case .edited:
            var paths = Set<String>()
            var unnamed = 0
            for call in mine {
                let named = call.diffs.map { $0.path } + call.locations.map(\.path)
                if named.isEmpty { unnamed += 1 }
                paths.formUnion(named)
            }
            let n = paths.count + unnamed
            return n == 1 ? String(localized: "mobile.agentChat.toolRun.edited.one", defaultValue: "edited a file", bundle: .module) : String(localized: "mobile.agentChat.toolRun.edited.other", defaultValue: "edited \(n) files", bundle: .module)
        case .read:
            let n = readCount(mine)
            return n == 1 ? String(localized: "mobile.agentChat.toolRun.read.one", defaultValue: "read a file", bundle: .module) : String(localized: "mobile.agentChat.toolRun.read.other", defaultValue: "read \(n) files", bundle: .module)
        case .searched: return mine.count == 1 ? String(localized: "mobile.agentChat.toolRun.searched.one", defaultValue: "ran a search", bundle: .module) : String(localized: "mobile.agentChat.toolRun.searched.other", defaultValue: "ran \(mine.count) searches", bundle: .module)
        case .web: return String(localized: "mobile.agentChat.toolRun.web", defaultValue: "searched the web", bundle: .module)
        case .ran: return mine.count == 1 ? String(localized: "mobile.agentChat.toolRun.ran.one", defaultValue: "ran a command", bundle: .module) : String(localized: "mobile.agentChat.toolRun.ran.other", defaultValue: "ran \(mine.count) commands", bundle: .module)
        }
    }

    // MARK: What a command did (commandActions.ts)

    /// A named action: its words, the bare phrase a group repeats, and the files a read opened.
    struct Action: Equatable, Sendable {
        var text: String
        var bare: String?
        var files: [String]?
        var more = false
    }

    /// `commandGroupSaid`: a finished group doing one kind of thing, "Searched for “x” twice".
    static func commandGroupSaid(_ calls: [ACPToolCall]) -> String? {
        guard calls.count >= 2, calls.allSatisfy(succeeded) else { return nil }
        var actions: [Action] = []
        for call in calls {
            guard let command = call.command, let action = commandAction(command), !action.more else { return nil }
            actions.append(action)
        }
        if actions.allSatisfy({ !($0.files ?? []).isEmpty }) {
            let n = Set(actions.flatMap { $0.files ?? [] }).count
            return n == 1 ? "Read 1 file" : "Read \(n) files"
        }
        let labels = Set(actions.map(\.text))
        let bare = Set(actions.map(\.bare))
        let phrase: String? = labels.count == 1 ? labels.first : (bare.count == 1 ? actions[0].bare : nil)
        guard let phrase else { return nil }
        return actions.count == 2 ? "\(phrase) twice" : "\(phrase) \(actions.count) times"
    }

    static func succeeded(_ call: ACPToolCall) -> Bool {
        call.status == .completed && (call.exitCode ?? 0) == 0
    }

    /// `singleFileRead`: the file of a standalone shell read.
    static func singleFileRead(_ command: String) -> String? {
        guard !command.contains("|"), let action = commandAction(command), !action.more,
              let files = action.files, files.count == 1, action.text.hasPrefix("Read ") else { return nil }
        return files[0]
    }

    /// What a command did, from the Mac's table; nil when the table does not name it.
    static func commandAction(_ command: String) -> Action? {
        let (step, more) = mainStep(command)
        if step.contains("$(") || step.contains("`") || step.contains("<(") || step.contains(">(") { return nil }
        let parts = Shell.stages(step)
        guard let first = parts.first, !first.writes, parts.dropFirst().allSatisfy(passesThrough) else { return nil }
        let words = Shell.unwrap(first.words.map(\.text))
        guard let program = words.first else { return nil }
        let args = Array(words.dropFirst())
        // A variable the label would show (`cat "$f"`): the Mac names it only from a value it can
        // read; the phone leaves it unnamed.
        let raws = first.words.suffix(args.count).map(\.raw)
        if raws.contains(where: { $0.range(of: #"\$\{?[A-Za-z_]"#, options: .regularExpression) != nil && !$0.hasPrefix("'") }) {
            return nil
        }
        guard var action = rule(baseName(program), args) else { return nil }
        action.more = more
        return action
    }

    private static func mainStep(_ command: String) -> (step: String, more: Bool) {
        let steps = Shell.steps(command.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !steps.isEmpty else { return ("", false) }
        var at = steps.firstIndex { !Shell.isSetup($0) && !Shell.isPlumbing($0) }
        if at == nil { at = steps.firstIndex { !Shell.isSetup($0) } }
        var more = at.map { $0 < steps.count - 1 } ?? false
        let index = at ?? 0
        more = more || steps[..<index].contains { baseName(Shell.unwrap(Shell.stages($0).first?.words.map(\.text) ?? []).first ?? "") == "sleep" }
        return (steps[index], more)
    }

    private static let filters: Set<String> = ["head", "tail", "cut", "wc", "jq", "column", "tr", "nl", "fold", "less", "more"]

    private static func isFilter(_ stage: Shell.Stage) -> Bool {
        guard !stage.writes, let head = stage.words.first else { return false }
        let name = baseName(head.text)
        let args = stage.words.dropFirst().map(\.text)
        if filters.contains(name) { return true }
        if name == "cat" { return stage.words.count == 1 }
        if name == "sort" { return !args.contains { $0.range(of: "^-[A-Za-z]*o|^--output|^--compress-program", options: .regularExpression) != nil } }
        if name == "uniq" { return args.filter { !$0.hasPrefix("-") || $0 == "-" }.count < 2 }
        if name == "grep" || name == "rg" { return stage.words.contains { $0.raw.range(of: "^-[A-Za-z]*v[A-Za-z]*$", options: .regularExpression) != nil } }
        if name == "sed" {
            return stage.words.count == 3 && stage.words[1].raw == "-n"
                && stage.words[2].text.range(of: #"^(?:\d+(?:,\d+)?|\$)p$"#, options: .regularExpression) != nil
        }
        return false
    }

    private static func passesThrough(_ stage: Shell.Stage) -> Bool {
        guard !stage.writes, let head = stage.words.first else { return false }
        let name = baseName(head.text)
        let args = stage.words.dropFirst().map(\.text)
        if isFilter(stage) || ["grep", "egrep", "fgrep"].contains(name) { return true }
        if name == "rg" { return !args.contains { $0 == "--pre" || $0.hasPrefix("--pre=") } }
        if name == "sed" { return sedPrintsOnly(args) }
        if name == "awk" { return awkPrintsOnly(args) }
        return false
    }

    private static let sedAddress = #"(?:\d+|\$|/(?:[^/\\]|\\.)*/[IM]*)(?:\s*,\s*(?:\d+|\$|/(?:[^/\\]|\\.)*/[IM]*|[+~]\d+))?"#

    private static func sedCommandPrintsOnly(_ command: String) -> Bool {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.range(of: "^(?:\(sedAddress))?\\s*!?\\s*(?:[pdqQ=nNPDgGhHxl{}]|[qQ]\\s*\\d+)?$", options: .regularExpression) != nil {
            return true
        }
        guard let sub = text.range(of: "^(?:\(sedAddress))?\\s*!?\\s*s", options: .regularExpression) else { return false }
        let chars = Array(text)
        var i = text.distance(from: text.startIndex, to: sub.upperBound)
        guard i < chars.count else { return false }
        let delim = chars[i]
        if delim == "\\" || delim == "\n" { return false }
        i += 1
        for _ in 0..<2 {
            while i < chars.count, chars[i] != delim { i += chars[i] == "\\" ? 2 : 1 }
            if i >= chars.count { return false }
            i += 1
        }
        return String(chars[i...]).range(of: "^[gpiImM0-9]*$", options: .regularExpression) != nil
    }

    private static func sedPrintsOnly(_ args: [String]) -> Bool {
        var scripts: [String] = []
        var positional = false
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "-e" || arg == "--expression" {
                i += 1
                scripts.append(i < args.count ? args[i] : "")
            } else if arg.hasPrefix("--expression=") {
                scripts.append(String(arg.dropFirst("--expression=".count)))
            } else if arg.range(of: "^-[nEr]+$", options: .regularExpression) != nil
                        || ["--quiet", "--silent", "--regexp-extended", "-u", "--unbuffered"].contains(arg) {
                // Prints only.
            } else if arg.hasPrefix("-") {
                return false
            } else if !positional, scripts.isEmpty {
                scripts.append(arg)
                positional = true
            }
            i += 1
        }
        guard !scripts.isEmpty else { return false }
        return scripts.allSatisfy { script in
            script.split(omittingEmptySubsequences: false, whereSeparator: { $0 == ";" || $0 == "\n" }).allSatisfy { sedCommandPrintsOnly(String($0)) }
        }
    }

    private static func awkPrintsOnly(_ args: [String]) -> Bool {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "-F" || arg == "-v" { i += 2; continue }
            if arg.range(of: "^-[Fv].", options: .regularExpression) != nil { i += 1; continue }
            if arg.hasPrefix("-") { return false }
            if arg.range(of: #"[>|]|system\s*\(|getline|@include|@load"#, options: .regularExpression) != nil { return false }
            i += 1
        }
        return true
    }

    // The table: program, then subcommand, to a verb and its main argument.

    private struct Parsed {
        var positional: [String] = []
        var flags: [String: String?] = [:]
        func has(_ names: String...) -> Bool { names.contains { flags[$0] != nil } }
        func value(_ names: String...) -> String? {
            for name in names { if let found = flags[name], let found { return found } }
            return nil
        }
    }

    private static func parse(_ words: [String], _ values: [String] = []) -> Parsed {
        var parsed = Parsed()
        var i = 0
        while i < words.count {
            let word = words[i]
            if word == "--" {
                parsed.positional += words[(i + 1)...]
                break
            }
            if word.hasPrefix("--"), let eq = word.firstIndex(of: "=") {
                parsed.flags[String(word[..<eq])] = String(word[word.index(after: eq)...])
            } else if word.hasPrefix("-"), word.count > 1 {
                if values.contains(word), i + 1 < words.count {
                    i += 1
                    parsed.flags[word] = words[i]
                } else {
                    parsed.flags[word] = .some(nil)
                }
            } else {
                parsed.positional.append(word)
            }
            i += 1
        }
        return parsed
    }

    private static func subject(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 80 ? String(line.prefix(79)).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func read(_ files: [String]) -> Action? {
        guard !files.isEmpty else { return nil }
        if files.count == 1 { return Action(text: "Read \(baseName(files[0]))", files: files) }
        var names: [String] = []
        for file in files.map(baseName) where !names.contains(file) { names.append(file) }
        return Action(text: "Read \(files.count) files (\(names.joined(separator: ", ")))", files: files)
    }

    private static func search(_ pattern: String?) -> Action? {
        guard let pattern, !pattern.isEmpty else { return nil }
        return Action(text: "Searched for “\(subject(pattern))”", bare: "Searched the code")
    }

    private static func listed(_ path: String?) -> Action {
        guard let path, path != ".", path != "./" else { return Action(text: "Listed files", bare: "Listed files") }
        return Action(text: "Listed \(oneLine(path))", bare: "Listed files")
    }

    private static let rgValues = ["-e", "--regexp", "-f", "--file", "-g", "--glob", "--iglob", "-t", "--type", "-T", "--type-not",
                                   "-A", "-B", "-C", "--context", "--after-context", "--before-context", "-m", "--max-count", "-M",
                                   "--max-columns", "-j", "--threads", "--sort", "--sortr", "--max-depth", "-d", "--type-add", "-r",
                                   "--replace", "--pre", "-E", "--encoding", "--colors", "--color"]
    private static let grepValues = ["-e", "--regexp", "-f", "--file", "-A", "-B", "-C", "-m", "--max-count", "--include", "--exclude",
                                     "--exclude-dir", "-d", "-D", "--label", "--color", "--colour"]

    private static func searched(_ args: [String], _ values: [String]) -> Action? {
        let parsed = parse(args, values)
        if parsed.has("--file") || args.contains(where: { $0.range(of: "^-[A-Za-z]*f", options: .regularExpression) != nil }) { return nil }
        if args.filter({ $0 == "-e" || $0 == "--regexp" || $0.hasPrefix("--regexp=") }).count > 1 { return nil }
        return search(parsed.value("-e", "--regexp") ?? parsed.positional.first)
    }

    private static func readFiles(_ args: [String], _ values: [String] = []) -> Action? {
        read(parse(args, values).positional.filter { $0 != "-" })
    }

    private static func tested(_ tool: String, _ args: [String]) -> Action {
        let file = parse(args, ["-t", "--test-name-pattern", "--timeout", "-p", "--package"]).positional
            .first { $0.range(of: #"\.\w+$"#, options: .regularExpression) != nil }
        return file.map { Action(text: "Ran tests in \(baseName($0))") } ?? Action(text: "Ran tests with \(tool)")
    }

    private static func packageManager(_ tool: String, _ args: [String]) -> Action? {
        let sub = args.first
        let rest = Array(args.dropFirst())
        switch sub {
        case nil, "install", "i", "add", "ci": return Action(text: "Installed packages with \(tool)")
        case "test", "t": return tested(tool, rest)
        case "build": return Action(text: "Built with \(tool)")
        case "run":
            let script = rest.first
            if script == "build" { return Action(text: "Built with \(tool)") }
            if script == "test" { return tested(tool, Array(rest.dropFirst())) }
            if let script, tool == "bun", script.range(of: #"\.[cm]?[jt]sx?$"#, options: .regularExpression) != nil {
                return Action(text: "Ran \(baseName(script))")
            }
            return nil
        case let sub?:
            return tool == "bun" && sub.range(of: #"\.[cm]?[jt]sx?$"#, options: .regularExpression) != nil
                ? Action(text: "Ran \(baseName(sub))") : nil
        }
    }

    private static func interpreter(_ args: [String]) -> Action? {
        if args.first == "-m" { return args.dropFirst().first == "pytest" ? Action(text: "Ran tests with pytest") : nil }
        guard let at = args.firstIndex(where: { !$0.hasPrefix("-") }) else { return nil }
        if args[..<at].contains(where: { ["-c", "-e", "--eval", "-"].contains($0) }) { return nil }
        let script = args[at]
        let isScript = script.range(of: #"\.(?:py|mjs|cjs|js|ts|tsx|rb|pl|sh|bash|zsh|swift)$"#, options: .regularExpression) != nil
        return isScript || script.contains("/") ? Action(text: "Ran \(baseName(script))") : nil
    }

    private static func git(_ args: [String]) -> Action? {
        var i = 0
        while i < args.count, args[i].hasPrefix("-") { i += ["-C", "-c", "--git-dir", "--work-tree"].contains(args[i]) ? 2 : 1 }
        guard i < args.count else { return nil }
        let rest = Array(args[(i + 1)...])
        switch args[i] {
        case "status": return Action(text: "Checked git status")
        case "diff": return Action(text: "Viewed the diff")
        case "log": return Action(text: "Read git history")
        case "fetch": return Action(text: "Fetched the latest commits")
        case "pull": return Action(text: "Pulled changes")
        case "show":
            guard let ref = parse(rest).positional.first else { return Action(text: "Viewed HEAD") }
            if let colon = ref.firstIndex(of: ":"), ref.index(after: colon) < ref.endIndex {
                return read([String(ref[ref.index(after: colon)...])])
            }
            return Action(text: "Viewed \(oneLine(ref))")
        case "add":
            let parsed = parse(rest)
            if parsed.has("-A", "--all", "-u", "--update") || parsed.positional.contains(".") || parsed.positional.isEmpty {
                return Action(text: "Staged all changes")
            }
            return Action(text: "Staged \(parsed.positional.map(baseName).joined(separator: ", "))")
        case "commit":
            let message = parse(rest, ["-m", "--message", "-F", "-C", "-c", "--author", "--date"]).value("-m", "--message")
            return message.map { Action(text: "Committed “\(subject(String($0.split(separator: "\n", omittingEmptySubsequences: false).first ?? "")))”") }
                ?? Action(text: "Committed changes")
        case "push":
            let parsed = parse(rest, ["-o", "--push-option", "--repo", "--receive-pack", "--exec"])
            let dryRun = parsed.has("--dry-run") || rest.contains { $0.range(of: "^-[a-zA-Z]*n[a-zA-Z]*$", options: .regularExpression) != nil }
            if dryRun || parsed.has("--mirror", "--all", "--tags", "--prune") || parsed.positional.count > 2 { return nil }
            let ref = parsed.positional.count > 1 ? parsed.positional[1] : nil
            var branch = ref.map { ref -> String in
                let start = ref.lastIndex(of: ":").map { ref.index(after: $0) } ?? ref.startIndex
                return String(ref[start...])
            }
            branch = branch.map { $0.hasPrefix("+") ? String($0.dropFirst()) : $0 }
            branch = branch.map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : $0 }
            if parsed.has("-d", "--delete") || ref?.hasPrefix(":") == true {
                return branch.map { Action(text: "Deleted remote branch \($0)") }
            }
            let force = ref?.hasPrefix("+") == true || parsed.has("-f", "--force", "--force-with-lease", "--force-if-includes")
            if force { return branch.map { Action(text: "Force-pushed \($0)") } ?? Action(text: "Force-pushed commits") }
            return branch.map { Action(text: "Pushed \($0)") } ?? Action(text: "Pushed commits")
        case "branch":
            let parsed = parse(rest)
            return parsed.positional.isEmpty && !parsed.has("-d", "-D", "-m", "-M", "-c", "-C", "--delete", "--move", "--copy")
                ? Action(text: "Listed branches") : nil
        default:
            return nil
        }
    }

    private static func fromTo(_ verb: String, _ args: [String]) -> Action? {
        let paths = parse(args, ["-t", "--target-directory", "-S", "--suffix"]).positional
        return paths.count == 2 ? Action(text: "\(verb) \(baseName(paths[0])) to \(baseName(paths[1]))") : nil
    }

    private static func rule(_ program: String, _ args: [String]) -> Action? {
        switch program {
        case "git": return git(args)
        case "rg":
            if args.contains(where: { $0 == "--pre" || $0.hasPrefix("--pre=") }) { return nil }
            return args.contains("--files") ? listed(parse(args, rgValues).positional.first) : searched(args, rgValues)
        case "grep", "egrep", "fgrep": return searched(args, grepValues)
        case "ls": return listed(parse(args, ["-I", "--ignore", "-w", "--width"]).positional.first)
        case "eza": return listed(parse(args).positional.first)
        case "tree": return listed(parse(args, ["-L", "-I", "-P"]).positional.first)
        case "find":
            if args.contains(where: { $0.range(of: "^-(?:delete|exec|execdir|ok|okdir|fprint|fprint0|fprintf|fls)$", options: .regularExpression) != nil }) {
                return nil
            }
            var at = 0
            while at < args.count, args[at].range(of: #"^-([HLP]|O\d*)$"#, options: .regularExpression) != nil || args[at] == "-D" {
                at += args[at] == "-D" ? 2 : 1
            }
            let root = at < args.count ? args[at] : nil
            return listed(root.flatMap { $0.range(of: "^[-(!)]", options: .regularExpression) == nil ? $0 : nil })
        case "cat": return readFiles(args)
        case "nl": return readFiles(args, ["-b", "-w", "-s", "-v", "-i", "-n"])
        case "bat": return readFiles(args, ["-r", "--line-range", "-l", "--language", "--style", "--theme", "-H", "--highlight-line"])
        case "head": return readFiles(args, ["-n", "-c", "--lines", "--bytes"])
        case "tail":
            if args.contains(where: { $0.range(of: "^-[A-Za-z]*[fF]", options: .regularExpression) != nil || $0 == "--follow" }) { return nil }
            return readFiles(args, ["-n", "-c", "--lines", "--bytes"])
        case "sed":
            let parsed = parse(args, ["-e", "-f"])
            if !parsed.has("-n") || parsed.has("-i", "--in-place") || args.contains(where: { $0.hasPrefix("-i") }) { return nil }
            if !sedPrintsOnly(args) { return nil }
            return parsed.has("-e") ? read(parsed.positional) : read(Array(parsed.positional.dropFirst()))
        case "cargo":
            let sub = args.first { !$0.hasPrefix("+") }
            if sub == "build" || sub == "b" { return Action(text: "Built with cargo") }
            if sub == "test" || sub == "t" || sub == "nextest" { return Action(text: "Ran tests with cargo") }
            if sub == "install" || sub == "add" || sub == "fetch" { return Action(text: "Installed packages with cargo") }
            return nil
        case "npm", "pnpm", "yarn", "bun": return packageManager(program, args)
        case "pytest", "vitest", "jest": return Action(text: "Ran tests with \(program)")
        case "python", "python3", "node", "ruby", "bash", "sh", "zsh", "tsx": return interpreter(args)
        case "deno": return args.first == "run" ? interpreter(Array(args.dropFirst())) : nil
        case "mkdir":
            let paths = parse(args, ["-m", "--mode"]).positional
            return paths.isEmpty ? nil : Action(text: "Created folder \(paths.joined(separator: ", "))")
        case "rm":
            let paths = parse(args).positional
            return paths.isEmpty ? nil : Action(text: "Removed \(paths.joined(separator: ", "))")
        case "mv": return fromTo("Moved", args)
        case "cp": return fromTo("Copied", args)
        default: return nil
        }
    }

    static func baseName(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.split(separator: "/").last.map(String.init) ?? path
    }
}

/// The shell reading `commandActions.ts` relies on (webviews `conversation/shellSteps.ts`): steps,
/// words, pipeline stages and their redirects, the wrappers before a program.
enum Shell {
    struct Word: Equatable, Sendable {
        var text: String
        var raw: String
    }

    struct Stage: Equatable, Sendable {
        var words: [Word] = []
        var writes = false
    }

    /// The steps of a command line: split at `&&`, `||`, `;`, `&` and new lines outside quotes and
    /// `$(…)`.
    static func steps(_ command: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quote: Character?
        var depth = 0
        let chars = Array(command)
        var i = 0
        func push() {
            let step = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !step.isEmpty, !keywordOnly(step) { out.append(stripKeyword(step)) }
            current = ""
        }
        while i < chars.count {
            let c = chars[i]
            if let open = quote {
                current.append(c)
                if c == "\\", open == "\"", i + 1 < chars.count { current.append(chars[i + 1]); i += 2; continue }
                if c == open { quote = nil }
                i += 1
                continue
            }
            if c == "'" || c == "\"" { quote = c; current.append(c); i += 1; continue }
            if c == "\\", i + 1 < chars.count { current.append(c); current.append(chars[i + 1]); i += 2; continue }
            if c == "$", i + 1 < chars.count, chars[i + 1] == "(" { depth += 1; current += "$("; i += 2; continue }
            if depth > 0 {
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                current.append(c)
                i += 1
                continue
            }
            if c == ";" || c == "\n" { push(); i += 1; continue }
            if c == "&", i + 1 < chars.count, chars[i + 1] == "&" { push(); i += 2; continue }
            if c == "|", i + 1 < chars.count, chars[i + 1] == "|" { push(); i += 2; continue }
            if c == "&", !(i > 0 && (chars[i - 1] == ">" || chars[i - 1] == "<")), !(i + 1 < chars.count && chars[i + 1] == ">") {
                push(); i += 1; continue
            }
            current.append(c)
            i += 1
        }
        push()
        return out
    }

    private static func keywordOnly(_ step: String) -> Bool {
        ["fi", "done", "esac", "then", "else", "do", "{", "}", "(", ")"].contains(step)
    }

    private static func stripKeyword(_ step: String) -> String {
        guard let range = step.range(of: #"^(?:if|then|else|elif|do|while|until|!)\s+"#, options: .regularExpression) else { return step }
        return String(step[range.upperBound...])
    }

    /// Words with quotes removed (`text`) and as typed (`raw`); "|" ends a stage.
    static func words(_ step: String) -> [Word?] {
        var out: [Word?] = []
        var text = ""
        var raw = ""
        var open = false
        var depth = 0
        let chars = Array(step)
        var i = 0
        func end() {
            if open { out.append(Word(text: text, raw: raw)) }
            text = ""
            raw = ""
            open = false
        }
        while i < chars.count {
            let c = chars[i]
            if depth > 0 {
                raw.append(c)
                text.append(c)
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                i += 1
                continue
            }
            if c.isWhitespace { end(); i += 1; continue }
            if c == "|" {
                end()
                if i + 1 < chars.count, chars[i + 1] == "&" { i += 1 }
                out.append(nil)
                i += 1
                continue
            }
            open = true
            if c == "'" {
                var j = i + 1
                while j < chars.count, chars[j] != "'" { j += 1 }
                text += String(chars[min(i + 1, chars.count)..<j])
                raw += String(chars[i..<min(j + 1, chars.count)])
                i = j + 1
                continue
            }
            if c == "\"" {
                raw.append(c)
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count { raw.append(chars[i]); i += 1 }
                    raw.append(chars[i])
                    text.append(chars[i])
                    i += 1
                }
                if i < chars.count { raw.append("\"") }
                i += 1
                continue
            }
            if c == "\\", i + 1 < chars.count {
                raw += String([c, chars[i + 1]])
                text.append(chars[i + 1])
                i += 2
                continue
            }
            if c == "$", i + 1 < chars.count, chars[i + 1] == "(" {
                raw += "$("
                text += "$("
                depth = 1
                i += 2
                continue
            }
            raw.append(c)
            text.append(c)
            i += 1
        }
        end()
        return out
    }

    /// A step's pipeline stages; a redirect to /dev/null or a descriptor is plumbing, any other
    /// writes a file.
    static func stages(_ step: String) -> [Stage] {
        let all = words(step)
        var out = [Stage()]
        var i = 0
        while i < all.count {
            guard let word = all[i] else {
                out.append(Stage())
                i += 1
                continue
            }
            let isQuoted = word.raw.first.map { "\"'`".contains($0) } ?? false
            if !isQuoted, let match = word.raw.range(of: #"^(\d*|&)(>&|>>?)"#, options: .regularExpression) {
                let op = String(word.raw[match])
                let attached = String(word.raw[match.upperBound...])
                var target = attached
                if attached.isEmpty, i + 1 < all.count, let next = all[i + 1] {
                    target = next.text
                    i += 1
                }
                let plumbing = target.range(of: "^/dev/(?:null|stdout|stderr)$", options: .regularExpression) != nil
                    || (op.hasSuffix(">&") && target.range(of: #"^(?:\d+|-)$"#, options: .regularExpression) != nil)
                if !plumbing { out[out.count - 1].writes = true }
                i += 1
                continue
            }
            out[out.count - 1].words.append(word)
            i += 1
        }
        return out.filter { !$0.words.isEmpty }
    }

    private static let assignment = #"^[A-Za-z_][A-Za-z0-9_]*="#

    /// The words from the program on: assignments and wrappers (`sudo`, `timeout 60`, `env`, `npx`) dropped.
    static func unwrap(_ words: [String]) -> [String] {
        var rest = words[...]
        while let head = rest.first {
            if head.range(of: assignment, options: .regularExpression) != nil { rest = rest.dropFirst(); continue }
            let name = MacToolRun.baseName(head)
            func drop(_ values: [String]) -> Int {
                var i = 1
                let list = Array(rest)
                while i < list.count, list[i].hasPrefix("-") { i += values.contains(list[i]) ? 2 : 1 }
                return i
            }
            switch name {
            case "sudo": rest = rest.dropFirst(drop(["-u", "-g", "-C", "-D", "-h", "-p", "-U"]))
            case "timeout", "gtimeout": rest = rest.dropFirst(drop(["-s", "--signal", "-k", "--kill-after"]) + 1)
            case "env": rest = rest.dropFirst(drop(["-u", "--unset", "-C", "--chdir", "-S"]))
            case "nice": rest = rest.dropFirst(drop(["-n", "--adjustment"]))
            case "time", "command", "exec", "nohup", "npx", "bunx", "uvx": rest = rest.dropFirst(drop([]))
            default: return Array(rest)
            }
        }
        return Array(rest)
    }

    private static let plumbing: Set<String> = ["cd", "ls", "echo", "printf", "pwd", "true", "false", ":", "sleep", "date", "[", "[[", "test"]
    private static let feeds: Set<String> = plumbing.union(["basename", "dirname", "realpath", "readlink", "cat", "head", "tail", "cut",
                                                           "tr", "wc", "sort", "which", "mktemp", "whoami", "hostname", "uname", "nproc"])

    static func isSetup(_ step: String) -> Bool {
        if step.range(of: #"^cd(?:\s+(?:"[^"]*"|'[^']*'|[^\s;&|$`]+))?\s*$"#, options: .regularExpression) != nil { return true }
        return step.range(of: #"^(?:export|pushd|set|unset|ulimit|umask)(?:\s|$)|^[A-Za-z_][A-Za-z0-9_]*=\S*$"#, options: .regularExpression) != nil
            && step.range(of: #"\$\(|`|[<>]\(|[|&]"#, options: .regularExpression) == nil
    }

    static func isPlumbing(_ step: String) -> Bool {
        let parts = stages(step)
        if parts.isEmpty { return true }
        if parts.contains(where: \.writes) { return false }
        if parts.contains(where: { $0.words.contains { $0.raw.contains("$(") || $0.raw.contains("`") } }) { return false }
        for (index, stage) in parts.enumerated() {
            let words = stage.words.map(\.text)
            if index == 0, words.allSatisfy({ $0.range(of: assignment, options: .regularExpression) != nil }) { continue }
            guard let program = unwrap(words).first else { continue }
            let name = MacToolRun.baseName(program)
            if plumbing.contains(name) || (index > 0 && feeds.contains(name)) { continue }
            return false
        }
        return true
    }
}
