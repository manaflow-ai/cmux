import Foundation

/// What the transcript draws for a turn, after grouping (the Mac's display groups, ``ToolRunGrouper``):
/// consecutive calls of one kind under one line ("Ran 3 commands"), an edit with a diff as its
/// snippet, thoughts in their places inside a run.
public enum TurnRow: Identifiable, Hashable, Sendable {
    case message(id: String, markdown: String)
    case thought(id: String, text: String)
    case tool(ACPToolCall)
    case toolGroup(ToolRun)
    case edit(ACPToolCall)
    case permission(PermissionRecord)
    case question(String)
    case subagents(id: String, ids: [String])
    case steer(SteeredMessage)

    public var id: String {
        switch self {
        case .steer(let message): "st-\(message.promptID)"
        case .subagents(let id, _): "s-\(id)"
        case .message(let id, _): "m-\(id)"
        case .thought(let id, _): "t-\(id)"
        case .tool(let call): "c-\(call.id)"
        // A run keeps the id of its first call from one call to many, so the
        // row is updated in place, never crossfaded with a new row.
        case .toolGroup(let run): "c-\(run.id)"
        case .edit(let call): "e-\(call.id)"
        case .permission(let record): "r-\(record.request.id)"
        case .question(let id): "q-\(id)"
        }
    }
}

extension AgentTurn {
    public var rows: [TurnRow] {
        TurnRowBuilder.rows(items, hidden: hiddenToolCalls, permissionTools: TurnRowBuilder.permissionTools(items)).rows
    }
}

/// The row rules (`AgentTurn.rows`) over `items[from...]`, with the item each row starts at, so
/// a list that changes at its tail builds rows from there only (`SubagentRowsMemo`). `from` must
/// start a stretch of calls and thoughts (the item after a message, a card or a steer), since a run
/// can take in the thoughts before it.
enum TurnRowBuilder {
    /// The tool calls a permission request covers (their pending row hides under its card).
    static func permissionTools(_ items: [TurnItem]) -> Set<String> {
        Set(items.compactMap { item -> String? in
            if case .permission(let record) = item { return record.request.toolCall.id }
            return nil
        })
    }

    /// A call or a thought of a stretch, with the item it came from.
    private enum Entry {
        case call(ACPToolCall)
        case thought(id: String, text: String)
    }

    static func rows(_ items: [TurnItem], hidden: Set<String>, permissionTools: Set<String>,
                     from: Int = 0) -> (rows: [TurnRow], starts: [Int]) {
        var rows: [TurnRow] = []
        var starts: [Int] = []
        // The calls and thoughts since the last message, card or steer: grouped as the Mac groups them.
        var stretch: [(entry: Entry, item: Int)] = []
        func add(_ row: TurnRow, _ start: Int) {
            rows.append(row)
            starts.append(start)
        }
        func flush() {
            guard !stretch.isEmpty else { return }
            let classes = stretch.map { part -> ToolRunClass in
                switch part.entry {
                case .thought: .thought
                case .call(let call): ToolRunClass.of(call)
                }
            }
            for group in ToolRunGrouper.groups(classes) {
                let parts = group.items.map { stretch[$0] }
                let start = parts.map(\.item).min() ?? 0
                func entry(_ part: (entry: Entry, item: Int)) -> ToolRunEntry {
                    switch part.entry {
                    case .call(let call): .call(call)
                    case .thought(let id, let text): .thought(id: id, text: Self.mergedThought(at: part.item, id: id, text: text, items: items))
                    }
                }
                func single(_ part: (entry: Entry, item: Int)) -> TurnRow {
                    switch part.entry {
                    case .call(let call): .tool(call)
                    case .thought(let id, let text): .thought(id: id, text: Self.mergedThought(at: part.item, id: id, text: text, items: items))
                    }
                }
                let runKind: ToolRunKind? = switch group {
                case .run(let kind, _): kind
                case .mcp(let at) where at.count > 1: .mcp
                case .sentRun: .sent
                case .subsessions: .subsessions
                default: nil
                }
                if let runKind {
                    let entries = parts.map(entry)
                    // An edit run of one call with its diff draws as that edit's snippet ("Edited a.ts +12 -3").
                    if runKind == .edits, entries.count == 1, let call = entries[0].call {
                        add(.edit(call), start)
                    } else {
                        let id = entries.first(where: { $0.call != nil })?.call?.id ?? entries[0].id
                        add(.toolGroup(ToolRun(id: id, kind: runKind, entries: entries)), start)
                    }
                } else {
                    for part in parts { add(single(part), part.item) }
                }
            }
            stretch = []
        }
        for index in from..<max(from, items.count) {
            switch items[index] {
            case .tool(let call):
                if hidden.contains(call.id) { continue }
                if permissionTools.contains(call.id), call.status == .pending { continue }
                stretch.append((.call(call), index))
            case .thought(let id, let text):
                stretch.append((.thought(id: id, text: text), index))
            case .message(let id, let markdown):
                flush()
                add(.message(id: id, markdown: markdown), index)
            case .permission(let record):
                flush()
                add(.permission(record), index)
            case .question(let question):
                flush()
                add(.question(question.id), index)
            case .subagents(let id, let ids):
                flush()
                add(.subagents(id: id, ids: ids), index)
            case .steer(let message):
                flush()
                add(.steer(message), index)
            }
        }
        flush()
        return (rows, starts)
    }

    /// A thought with the thoughts right after it (consecutive thoughts are one, thoughts.ts
    /// `mergeThoughts`): their texts, a blank line apart.
    private static func mergedThought(at index: Int, id: String, text: String, items: [TurnItem]) -> String {
        var texts = [text]
        var next = index + 1
        while next < items.count, case .thought(_, let more) = items[next] {
            texts.append(more)
            next += 1
        }
        return texts.count == 1 ? text : texts.joined(separator: "\n\n")
    }
}

extension TurnRow {
    /// Port of the Mac transcript's `lateSteersLast` (turns.ts), for an ended turn: a person's steer
    /// with no tool call started after it draws under the turn's work and over its final reply (Leo,
    /// 2026-11-25: "worked for above my message and then yours and then boom that's it"). The agent's
    /// message rows just above the first such steer move with the reply. `rows` itself when none move.
    static func lateSteersLast(_ rows: [TurnRow]) -> [TurnRow] {
        func calls(_ row: TurnRow) -> [ACPToolCall] {
            switch row {
            case .tool(let call), .edit(let call): [call]
            case .toolGroup(let run): run.calls
            default: []
            }
        }
        func isLateSteer(_ row: TurnRow) -> Bool {
            if case .steer(let message) = row { return message.incoming == nil }
            return false
        }
        func isMessage(_ row: TurnRow) -> Bool {
            if case .message = row { return true }
            return false
        }
        var late = -1
        scan: for at in stride(from: rows.count - 1, through: 0, by: -1) {
            if isLateSteer(rows[at]), case .steer(let steer) = rows[at] {
                // A call below it that started after the send (or has no start time) was the agent's work on it.
                for below in rows[(at + 1)...] {
                    for call in calls(below) where call.startedAt.map({ $0 >= steer.at }) ?? true { break scan }
                }
                late = at
            }
        }
        guard late >= 0 else { return rows }
        var from = late
        while from > 0, isMessage(rows[from - 1]) { from -= 1 }
        let region = Array(rows[from...])
        guard let reply = rows.lastIndex(where: isMessage), reply >= from else { return rows }
        let steers = region.filter(isLateSteer)
        let said = region.filter(isMessage)
        let work = region.filter { !isLateSteer($0) && !isMessage($0) }
        let reordered = work + steers + said
        guard reordered != region else { return rows }
        return Array(rows[..<from]) + reordered
    }
}

/// Wording for tool rows and groups (acpmux en strings).
public struct ToolWording: Sendable {
    public init() {}

    public func verb(_ call: ACPToolCall) -> (verb: String, object: String?) {
        let running = call.isRunning
        switch call.kind {
        case .read:
            return (running ? "Reading" : "Read", call.locations.first.map { ($0.path as NSString).lastPathComponent } ?? strip(call.title, "Read "))
        case .edit, .fileChange:
            return (running ? "Editing" : "Edited", call.locations.first.map { ($0.path as NSString).lastPathComponent } ?? strip(call.title, "Edit "))
        case .delete:
            return (running ? "Deleting" : "Deleted", call.locations.first.map { ($0.path as NSString).lastPathComponent })
        case .move:
            return (running ? "Moving" : "Moved", call.locations.first.map { ($0.path as NSString).lastPathComponent })
        case .search:
            // toolPaths.ts `canonicalLabel`: "Search for {pattern}".
            return ("Search for", call.rawInput?["pattern"]?.stringValue ?? strip(call.title, "Search "))
        case .execute:
            let verb = call.status == .pending ? "Run" : (running ? "Running" : (call.isFailed ? "Failed" : "Ran"))
            return (verb, call.command ?? call.title)
        case .fetch:
            return (running ? "Fetching" : "Fetched", call.title)
        case .think:
            return ("Thought", nil)
        case .switchMode:
            return ("Switched mode", nil)
        case .other:
            // An MCP call reads as Claude Code words it, never as `mcp__<server>__<tool>`.
            if MCPCallName(call) != nil { return (mcpLine(call, running: running), nil) }
            return (call.title.isEmpty ? "Used a tool" : call.title, nil)
        }
    }

    private func strip(_ title: String, _ prefix: String) -> String {
        title.hasPrefix(prefix) ? String(title.dropFirst(prefix.count)) : title
    }

    public func symbol(_ call: ACPToolCall) -> String {
        if call.isFailed { return "exclamationmark.triangle.fill" }
        switch call.kind {
        // The Mac's row glyphs (toolRowModel.tsx): an open book for reads, a terminal for commands.
        case .read: return "book"
        case .edit, .fileChange: return "pencil"
        case .delete: return "trash"
        case .move: return "arrow.right.doc.on.clipboard"
        case .search: return "magnifyingglass"
        case .execute: return "apple.terminal"
        case .fetch: return "globe"
        case .think: return "brain"
        case .switchMode: return "arrow.triangle.swap"
        case .other: return call.hasImages ? "photo" : "puzzlepiece.extension"
        }
    }

    /// "Read 3 files, searched the code, ran 2 commands".
    public func summary(_ calls: [ACPToolCall]) -> String {
        var parts: [(String, Int)] = []
        func add(_ key: String) {
            if let index = parts.firstIndex(where: { $0.0 == key }) { parts[index].1 += 1 } else { parts.append((key, 1)) }
        }
        var readPaths = Set<String>()
        for call in calls {
            switch call.kind {
            case .read:
                if let path = call.locations.first?.path, !readPaths.insert(path).inserted { continue }
                add("read")
            case .edit, .fileChange, .delete, .move: add("edit")
            case .search: add("search")
            case .execute: add("run")
            case .fetch: add("web")
            default: add("tool")
            }
        }
        let running = calls.contains(where: \.isRunning)
        let phrases = parts.map { key, n -> String in
            switch key {
            case "read": return n == 1 ? "read a file" : "read \(n) files"
            case "edit": return n == 1 ? "edited a file" : "edited \(n) files"
            case "search": return n == 1 ? "searched the code" : "ran \(n) searches"
            case "run": return running && n == 1 ? "running a command" : (n == 1 ? "ran a command" : "ran \(n) commands")
            case "web": return "searched the web"
            default: return n == 1 ? "used a tool" : "used \(n) tools"
            }
        }
        let text = phrases.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// A duration worth showing: none under a millisecond, which read "0ms" (a replayed history
    /// stamps a call's or turn's start and end together, so it has no real duration).
    public func shown(_ seconds: TimeInterval?) -> TimeInterval? {
        guard let seconds, seconds >= 0.001 else { return nil }
        return seconds
    }

    /// A finished call's or run's time, as the Mac's `toolDuration` (toolGroups.ts): "840ms", "4.2s",
    /// "2m 5s", "1h 4m 3s".
    public func duration(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "\(Int((seconds * 1000).rounded()))ms" }
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let total = Int(seconds.rounded())
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return ["\(h)h", m > 0 ? "\(m)m" : nil, s > 0 ? "\(s)s" : nil].compactMap(\.self).joined(separator: " ")
    }
}

extension Array where Element == TurnRow {
    /// Whether a running turn shows the "Working" label after its rows
    /// (SPEC 4.5). The label marks where the next block will start, so it
    /// is hidden while the last row already shows live progress (streaming
    /// text or thinking, a running tool with its own shimmer and spinner)
    /// or waits on the person (an open permission or question card).
    public var needsWorkingIndicator: Bool {
        guard let last else { return true }
        switch last {
        case .message, .thought, .question:
            return false
        case .tool(let call), .edit(let call):
            return !call.isRunning
        case .toolGroup(let run):
            return !run.calls.contains(where: \.isRunning)
        case .permission(let record):
            return record.resolution != nil
        // A message just steered in: the agent is still working on it.
        case .subagents, .steer:
            return true
        }
    }
}

extension AgentTurn {
    /// Header of a message's context menu (SPEC 4.4, ChatGPT "Today, 11:51 AM"):
    /// "Today, 3:03 PM", "Yesterday, 9:12 AM", the weekday within a week,
    /// else the date.
    public static func menuTimestamp(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        var time = Date.FormatStyle.dateTime.hour().minute()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.locale = locale
        let clock = date.formatted(time)
        if calendar.isDate(date, inSameDayAs: now) { return "Today, \(clock)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(clock)"
        }
        var day: Date.FormatStyle
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)), date >= weekAgo, date <= now {
            day = Date.FormatStyle.dateTime.weekday(.wide)
        } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            day = Date.FormatStyle.dateTime.month(.abbreviated).day()
        } else {
            day = Date.FormatStyle.dateTime.month(.abbreviated).day().year()
        }
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.locale = locale
        return "\(date.formatted(day)), \(clock)"
    }
}
