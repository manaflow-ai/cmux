import Foundation

/// A turn's display groups, the Mac transcript's rule (cmux-tui acpmux-book `translate/groups.rs`,
/// webviews acpmux `conversation/toolGroups.ts`): consecutive commands or searches gather under one
/// line ("Ran 3 commands"); an edit run gathers from two calls, or from one whose first call has a
/// diff; reads never gather, each keeps its row; calls to one MCP tool gather from one call;
/// adjacent sub-session starts gather; two or more sent messages in a row gather into "Sent N
/// messages"; a card keeps its own row. A thought between two commands, reads or searches stays
/// inside their run, in its place; the thoughts that lead into such a run open it; a thought before
/// anything else draws on its own. All three read `display-groups-cases.json` (the daemon's
/// `groups_tests.rs`, the page's `displayGroupCases.test.ts`, this kit's `TranscriptParityTests`),
/// so the phone cannot drift from the Mac.
public enum ToolRunKind: String, Hashable, Sendable {
    case commands, reads, edits, searches
    /// Calls to one MCP tool.
    case mcp
    /// Two or more messages sent to other agents.
    case sent
    /// Two or more adjacent sub-session starts.
    case subsessions
}

/// One entry of a gathered run: a call, or a thought that came between its calls (or led into it).
public enum ToolRunEntry: Hashable, Sendable, Identifiable {
    case call(ACPToolCall)
    case thought(id: String, text: String)

    public var id: String {
        switch self {
        case .call(let call): "c-\(call.id)"
        case .thought(let id, _): "t-\(id)"
        }
    }

    public var call: ACPToolCall? {
        if case .call(let call) = self { return call }
        return nil
    }
}

/// A gathered run of calls, as one row ("Ran 3 commands", "Edited 2 files").
public struct ToolRun: Hashable, Sendable {
    /// Its first call's id (the thoughts that led into it come before that call): a run born at its
    /// first call keeps its id as it grows (toolGroups.ts `groupId`).
    public var id: String
    public var kind: ToolRunKind
    public var entries: [ToolRunEntry]

    public init(id: String, kind: ToolRunKind, entries: [ToolRunEntry]) {
        self.id = id
        self.kind = kind
        self.entries = entries
    }

    /// Its calls, in order (without the thoughts between them).
    public var calls: [ACPToolCall] { entries.compactMap(\.call) }
}

/// What one entry of a turn is, for grouping (groups.rs `Class`).
enum ToolRunClass: Equatable, Sendable {
    case thought
    /// A call that gathers with calls of its kind; `diff`: an edit carrying a diff.
    case run(ToolRunKind, diff: Bool)
    /// A call to an MCP tool, by `server.tool`.
    case mcp(String)
    case subsessionStart
    /// A call that sent `parts` messages to other agents.
    case sent(parts: Int)
    /// A coordination card (who else, a sub-session waited on), or a call holding pictures: its own row.
    case card
    /// Any other call: its own row.
    case plain

    /// How the Mac classifies `call` (toolGroups.ts `toolGroupKind`, mcpCalls.ts, subsessionCalls.ts).
    static func of(_ call: ACPToolCall) -> ToolRunClass {
        if WhoElseCall(call) != nil || call.hasImages { return .card }
        if let mcp = MCPCallName(call) {
            switch (mcp.server, mcp.tool) {
            case ("cmux-subsessions", "start_session"): return .subsessionStart
            case ("cmux-sessions", "send_to_session"), ("cmux-subsessions", "send_message"): return .sent(parts: 1)
            case ("cmux-subsessions", _), ("cmux-sessions", _): return .card
            default: return .mcp("\(mcp.server).\(mcp.tool)")
            }
        }
        switch call.kind {
        case .execute:
            // Only calls with a command line are commands; a finished shell read of one file is a read.
            guard let command = call.command, !command.trimmingCharacters(in: .whitespaces).isEmpty else { return .plain }
            if !call.isRunning, !call.isFailed, ShellRead.singleFile(command) != nil { return .run(.reads, diff: false) }
            return .run(.commands, diff: false)
        case .read:
            return .run(.reads, diff: false)
        case .edit, .delete, .move, .fileChange:
            // An edit still waiting for its permission draws as the call, not as "Edited" (cx-p5fgx).
            return call.status == .pending ? .plain : .run(.edits, diff: !call.diffs.isEmpty)
        case .search:
            return .run(.searches, diff: false)
        default:
            return .plain
        }
    }
}

/// One drawn group: indexes into the classes ``ToolRunGrouper/groups(_:)`` was given (groups.rs `Group`).
enum ToolRunGroup: Equatable, Sendable {
    case run(ToolRunKind, [Int])
    case item(Int)
    case mcp([Int])
    case subsessions([Int])
    case card(Int)
    case sent(Int)
    case sentRun([Int])

    var items: [Int] {
        switch self {
        case .run(_, let items), .mcp(let items), .subsessions(let items), .sentRun(let items): items
        case .item(let at), .card(let at), .sent(let at): [at]
        }
    }
}

/// groups.rs `display_groups`, line for line.
enum ToolRunGrouper {
    private struct Open {
        var kind: ToolRunKind
        var items: [Int]
        var lead: Int
        var firstDiff: Bool
    }

    static func groups(_ classes: [ToolRunClass]) -> [ToolRunGroup] {
        var groups: [ToolRunGroup] = []
        var run: Open?
        var mcp: (key: String, items: [Int])?
        var starts: [Int] = []
        var held: [Int] = []
        var lead: [Int] = []
        func flushLead() {
            groups += lead.map(ToolRunGroup.item)
            lead = []
        }
        func close(keep: Bool) {
            if starts.count == 1 { groups.append(.card(starts[0])) } else if starts.count > 1 { groups.append(.subsessions(starts)) }
            starts = []
            if let open = mcp { groups.append(.mcp(open.items)) }
            mcp = nil
            if let open = run {
                let calls = open.items.count - open.lead
                // Reads never gather under a "Read N files" line (Lucas, 2026-11-14).
                if open.kind != .reads, calls >= 2 || (open.kind == .edits && open.firstDiff) {
                    groups.append(.run(open.kind, open.items))
                } else {
                    groups += open.items.map(ToolRunGroup.item)
                }
            }
            run = nil
            if keep { lead += held } else { groups += held.map(ToolRunGroup.item) }
            held = []
        }
        for (at, cls) in classes.enumerated() {
            switch cls {
            case .thought:
                // Consecutive thoughts are one: the first stands for them.
                if at > 0, classes[at - 1] == .thought { continue }
                if let open = run, open.kind != .edits {
                    held.append(at)
                } else {
                    close(keep: true)
                    lead.append(at)
                }
            case .subsessionStart:
                if starts.isEmpty {
                    close(keep: false)
                    flushLead()
                }
                starts.append(at)
            case .mcp(let key) where mcp?.key == key:
                mcp?.items.append(at)
            case .run(let kind, _) where run?.kind == kind:
                run?.items += held
                run?.items.append(at)
                held = []
            default:
                close(keep: true)
                switch cls {
                case .run(let kind, let diff) where kind != .edits:
                    run = Open(kind: kind, items: lead + [at], lead: lead.count, firstDiff: diff)
                    lead = []
                default:
                    flushLead()
                    switch cls {
                    case .sent(let parts): groups += Array(repeating: .sent(at), count: max(parts, 1))
                    case .card: groups.append(.card(at))
                    case .mcp(let key): mcp = (key, [at])
                    case .run(let kind, let diff): run = Open(kind: kind, items: [at], lead: 0, firstDiff: diff)
                    default: groups.append(.item(at))
                    }
                }
            }
        }
        close(keep: false)
        flushLead()
        return withSentRuns(groups)
    }

    /// `groups` with each run of two or more sent messages as one ``ToolRunGroup/sentRun(_:)``.
    private static func withSentRuns(_ groups: [ToolRunGroup]) -> [ToolRunGroup] {
        var out: [ToolRunGroup] = []
        var sent: [Int] = []
        var count = 0
        func flush() {
            if count >= 2 { out.append(.sentRun(sent)) } else if let at = sent.first { out.append(.sent(at)) }
            sent = []
            count = 0
        }
        for group in groups {
            if case .sent(let at) = group {
                if sent.last != at { sent.append(at) }
                count += 1
                continue
            }
            flush()
            out.append(group)
        }
        flush()
        return out
    }
}

/// An MCP call's server and tool (mcpCalls.ts `mcpCall`): Claude Code names it
/// `mcp__<server>__<tool>`; Codex nests `{server, tool, arguments}` in its input.
struct MCPCallName: Equatable, Sendable {
    var server: String
    var tool: String

    init?(_ call: ACPToolCall) {
        let title = call.title.trimmingCharacters(in: .whitespaces)
        if title.hasPrefix("mcp__") {
            let rest = title.dropFirst(5)
            guard let split = rest.range(of: "__") else { return nil }
            let server = String(rest[..<split.lowerBound]), tool = String(rest[split.upperBound...])
            guard !server.isEmpty, !tool.isEmpty else { return nil }
            self.server = server
            self.tool = tool
            return
        }
        if call.command == nil, let server = call.rawInput?["server"]?.stringValue, let tool = call.rawInput?["tool"]?.stringValue,
           call.rawInput?["arguments"] != nil {
            self.server = server
            self.tool = tool
            return
        }
        return nil
    }
}

/// A shell line that reads one file and does nothing else (commandActions.ts `singleFileRead`, its
/// common shapes): `cat a.ts`, `sed -n 94,104p a.swift`, `head -n 40 a.ts`, `tail a.log`, `nl a.ts`.
enum ShellRead {
    static func singleFile(_ command: String) -> String? {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // One step only: no pipes, chains, redirects or substitutions.
        guard !line.isEmpty, line.rangeOfCharacter(from: CharacterSet(charactersIn: "|;&<>`$()\n")) == nil else { return nil }
        let words = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let program = words.first else { return nil }
        let args = Array(words.dropFirst())
        switch program {
        case "cat", "nl", "bat":
            let files = args.filter { !$0.hasPrefix("-") }
            return files.count == 1 && args.count == files.count + args.filter { $0 == "-n" }.count ? files[0] : nil
        case "head", "tail":
            var rest = args[...]
            if let flag = rest.first, flag == "-n" || flag == "-c" { rest = rest.dropFirst(2) } else if let flag = rest.first, flag.hasPrefix("-"), Int(flag.dropFirst()) != nil { rest = rest.dropFirst() }
            return rest.count == 1 && !rest[rest.startIndex].hasPrefix("-") ? rest.first : nil
        case "sed":
            // `sed -n 'A,Bp' FILE`
            guard args.count == 3, args[0] == "-n" else { return nil }
            let script = args[1].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            guard script.hasSuffix("p"), script.dropLast().allSatisfy({ $0.isNumber || $0 == "," }) else { return nil }
            return args[2]
        default:
            return nil
        }
    }
}

// MARK: Words

extension ToolWording {
    /// A gathered run's line, the Mac's `toolGroupLabel` (toolGroups.ts) with its en strings:
    /// "Ran 3 commands" / "Running 2 commands", "Read 4 files", "Ran 2 searches", "Edited App.tsx" /
    /// "Edited 3 files", "Sent 2 messages".
    public func runLabel(_ run: ToolRun) -> String {
        let calls = run.calls
        let running = calls.contains(where: \.isRunning)
        switch run.kind {
        case .commands:
            return running ? "Running \(calls.count) commands" : "Ran \(calls.count) commands"
        case .reads:
            let n = Self.readCount(calls)
            return n == 1 ? "Read 1 file" : "Read \(n) files"
        case .searches:
            return "Ran \(calls.count) searches"
        case .edits:
            let files = Self.editedPaths(calls)
            let n = files.count + calls.filter { $0.diffs.isEmpty }.count
            return n == 1 && files.count == 1 ? "Edited \(Self.fileName(files[0]))" : "Edited \(n) files"
        case .mcp:
            guard let first = calls.first else { return "Used a tool" }
            let one = mcpLine(first, running: running)
            return calls.count == 1 ? one : (calls.count == 2 ? "\(one) twice" : "\(one) \(calls.count) times")
        case .sent:
            return calls.count == 1 ? "Sent a message" : "Sent \(calls.count) messages"
        case .subsessions:
            return "Started \(calls.count) sessions"
        }
    }

    /// The +/- line counts an edit run's line draws after its words (`EditCounts`).
    public func runCounts(_ run: ToolRun) -> (additions: Int, deletions: Int)? {
        guard run.kind == .edits else { return nil }
        var added = 0, removed = 0, any = false
        for call in run.calls {
            for diff in call.diffs {
                any = true
                let counts = Self.lineCounts(old: diff.oldText ?? "", new: diff.newText)
                added += counts.additions
                removed += counts.deletions
            }
        }
        return any ? (added, removed) : nil
    }

    /// The run's glyph (ToolGroupRow.tsx): a terminal for commands, a book for reads, a pencil for
    /// edits, a magnifier for searches; a warning when a call failed.
    public func runSymbol(_ run: ToolRun) -> String {
        if run.calls.contains(where: \.isFailed) { return "exclamationmark.triangle.fill" }
        switch run.kind {
        case .commands: return "apple.terminal"
        case .reads: return "book"
        case .edits: return "pencil"
        case .searches: return "magnifyingglass"
        case .mcp: return "puzzlepiece.extension"
        case .sent: return "paperplane"
        case .subsessions: return "bubble.left.and.bubble.right"
        }
    }

    /// An MCP call as Claude Code words it (mcpCalls.ts `mcpUsing`): "Using github: search issues"
    /// while it runs, "Used github: search issues" once done.
    public func mcpLine(_ call: ACPToolCall, running: Bool) -> String {
        guard let name = MCPCallName(call) else { return call.title }
        let server = name.server.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        let tool = Self.words(name.tool).joined(separator: " ")
        return "\(running ? "Using" : "Used") \(server.isEmpty ? name.server : server): \(tool.isEmpty ? name.tool : tool)"
    }

    /// `snake_case`, `kebab-case` and `camelCase` as lower-case words.
    static func words(_ name: String) -> [String] {
        var out: [String] = []
        var word = ""
        for char in name {
            if char == "_" || char == "-" || char == " " {
                if !word.isEmpty { out.append(word.lowercased()); word = "" }
            } else if char.isUppercase, let last = word.last, last.isLowercase {
                out.append(word.lowercased())
                word = String(char)
            } else {
                word.append(char)
            }
        }
        if !word.isEmpty { out.append(word.lowercased()) }
        return out
    }

    /// The distinct files a run of reads opened, by their locations, or one per call without any.
    static func readCount(_ calls: [ACPToolCall]) -> Int {
        var paths = Set<String>()
        var unnamed = 0
        for call in calls {
            if call.locations.isEmpty {
                if let path = call.command.flatMap(ShellRead.singleFile) { paths.insert(path) } else { unnamed += 1 }
            }
            for location in call.locations { paths.insert(location.path) }
        }
        return paths.count + unnamed
    }

    /// The files an edit run's diffs changed, each once, in order.
    static func editedPaths(_ calls: [ACPToolCall]) -> [String] {
        var seen = Set<String>()
        return calls.flatMap { $0.diffs.map(\.path) }.filter { seen.insert($0).inserted }
    }

    static func fileName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// Added and removed lines between two texts (a line-set difference, as the snippet header counts).
    static func lineCounts(old: String, new: String) -> (additions: Int, deletions: Int) {
        let before = old.isEmpty ? [] : old.split(separator: "\n", omittingEmptySubsequences: false)
        let after = new.isEmpty ? [] : new.split(separator: "\n", omittingEmptySubsequences: false)
        // Longest common subsequence on lines (small edits; capped so a huge file stays cheap).
        guard before.count * after.count <= 250_000 else { return (after.count, before.count) }
        var row = [Int](repeating: 0, count: after.count + 1)
        for a in before {
            var diagonal = 0
            for (j, b) in after.enumerated() {
                let above = row[j + 1]
                row[j + 1] = a == b ? diagonal + 1 : max(row[j + 1], row[j])
                diagonal = above
            }
        }
        let common = row[after.count]
        return (after.count - common, before.count - common)
    }

    /// The 1:1 duration a finished turn's line reads (turns.ts `formatDuration`): "1h 3m", "1m 9s",
    /// "42s", zero units dropped, under a second "0s".
    public static func turnSpan(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        guard total > 0 else { return "0s" }
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return [h > 0 ? "\(h)h" : nil, m > 0 ? "\(m)m" : nil, s > 0 ? "\(s)s" : nil].compactMap(\.self).joined(separator: " ")
    }
}

/// A thought's row line and what opens under it (thoughtRowModel.ts `thoughtHead`): the thought's own
/// first line (a heading's words without its `**`, else the text up to its first break), and every
/// line after it.
public struct ThoughtHead: Equatable, Sendable {
    public var line: String
    public var rest: String

    /// The row's words: its line, or "Thought" for a thought with no words yet.
    public var title: String { line.isEmpty ? "Thought" : line }

    public init(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        var at = 0
        while at < lines.count, lines[at].trimmingCharacters(in: .whitespaces).isEmpty { at += 1 }
        let first = at < lines.count ? lines[at].trimmingCharacters(in: .whitespaces) : ""
        let after = at + 1 < lines.count ? Array(lines[(at + 1)...]) : []
        var rest = after.joined(separator: "\n")
        rest = rest.replacingOccurrences(of: "^\\s*\\n", with: "", options: .regularExpression)
        while rest.last?.isWhitespace == true { rest.removeLast() }
        line = Self.heading(first) ?? first
        self.rest = rest
    }

    /// A whole-line heading (thoughts.ts `HEADING`): Codex's `**Heading**`, some models' `# Heading`.
    private static func heading(_ line: String) -> String? {
        let pattern = #"^\s*(?:#{1,6}\s+(.+?)\s*#*|\*\*([^*]+?)\*\*)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        for group in 1...2 {
            if let range = Range(match.range(at: group), in: line) {
                let title = line[range].trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { return title }
            }
        }
        return nil
    }
}
