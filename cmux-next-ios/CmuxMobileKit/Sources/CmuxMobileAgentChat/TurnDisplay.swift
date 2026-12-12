import Foundation

/// What the transcript draws for a turn, after grouping (SPEC 6.4, acpmux `toolGroups.ts`):
/// consecutive tool calls with no prose between them become one summary row;
/// edits with diffs stand alone as diff snippets.
public enum TurnRow: Identifiable, Hashable, Sendable {
    case message(id: String, markdown: String)
    case thought(id: String, text: String)
    case tool(ACPToolCall)
    case toolGroup(id: String, calls: [ACPToolCall])
    case edit(ACPToolCall)
    case permission(PermissionRecord)
    case question(String)
    case subagents(id: String, ids: [String])
    case steer(SteeredMessage)
    /// A note acpmux wrote where it happened (``AgentNotice``): one quiet line.
    case notice(AgentNotice)

    public var id: String {
        switch self {
        case .notice(let notice): "n-\(notice.id)"
        case .steer(let message): "st-\(message.promptID)"
        case .subagents(let id, _): "s-\(id)"
        case .message(let id, _): "m-\(id)"
        case .thought(let id, _): "t-\(id)"
        case .tool(let call): "c-\(call.id)"
        // A run keeps the id of its first call from one call to many, so the
        // row is updated in place, never crossfaded with a new row.
        case .toolGroup(let id, _): "c-\(id)"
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
/// a list that changes at its tail builds rows from there only (`SubagentRowsMemo`).
///
/// The rows are the Mac pane's at Normal detail (webviews `toolGroups.ts`, `runStretches`, Aziz
/// 2026-12-03: "full parity with mac"): thoughts draw nothing and split no run; consecutive calls
/// are one run, drawn as one line (a lone call, one group "Ran 3 commands", or a stretch of several
/// groups "Read 2 files and ran a command", `MacToolRun.label`). An approved ask draws nothing; a
/// refused or cancelled one draws its record. A reply with no text splits nothing.
enum TurnRowBuilder {
    /// The tool calls a permission request covers (their pending row hides under its card).
    static func permissionTools(_ items: [TurnItem]) -> Set<String> {
        Set(items.compactMap { item -> String? in
            if case .permission(let record) = item { return record.request.toolCall.id }
            return nil
        })
    }

    static func rows(_ items: [TurnItem], hidden: Set<String>, permissionTools: Set<String>,
                     from: Int = 0) -> (rows: [TurnRow], starts: [Int]) {
        var rows: [TurnRow] = []
        var starts: [Int] = []
        var pending: [ACPToolCall] = []
        var pendingStart = 0
        func add(_ row: TurnRow, _ start: Int) {
            rows.append(row)
            starts.append(start)
        }
        func flush() {
            switch pending.count {
            case 0: break
            // A lone edit keeps its diff snippet (the Mac draws an "Edited <file>" line that opens to it).
            // A failed call keeps the diffs it proposed, but nothing was edited: it stays a tool row,
            // "Couldn't edit dial.rs" with its red mark, as the Mac marks it failed (EditedFilesCard.tsx).
            case 1 where !pending[0].diffs.isEmpty && !pending[0].isFailed: add(.edit(pending[0]), pendingStart)
            case 1: add(.tool(pending[0]), pendingStart)
            default: add(.toolGroup(id: pending[0].id, calls: pending), pendingStart)
            }
            pending = []
        }
        for index in from..<max(from, items.count) {
            switch items[index] {
            case .tool(let call):
                if hidden.contains(call.id) {
                    continue
                } else if permissionTools.contains(call.id), call.status == .pending {
                    continue
                } else if WhoElseCall(call) != nil {
                    // "Who else is working on these files" stands alone: its row draws as the card.
                    flush()
                    add(.tool(call), index)
                } else {
                    if pending.isEmpty { pendingStart = index }
                    pending.append(call)
                }
            case .thought:
                // Normal detail draws no thoughts, and a thought splits no run (it sits in the run's step).
                continue
            case .message(let id, let markdown):
                // A reply with no text draws nothing, so it splits nothing (turns.ts `drawsNothing`).
                if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                // Reasoning the model wrote into its reply's text (`<think>`, `<thought>`) is a
                // thought, never the answer (InlineThoughts, the Mac's `inlineThoughts.ts`): like a
                // thought, it draws nothing and splits no run (cmux#74479).
                guard let parts = InlineThoughts.parts(markdown) else {
                    flush()
                    add(.message(id: id, markdown: markdown), index)
                    continue
                }
                // The last words to the person keep the message's id (its answer, actions and Find
                // keys stay the row's); the pieces before it take ids under it.
                let lastSaid = parts.lastIndex { !$0.thought }
                for (at, part) in parts.enumerated() where !part.thought {
                    flush()
                    add(.message(id: at == lastSaid ? id : "\(id):said-\(at)", markdown: part.text), index)
                }
            case .permission(let record):
                // An approved ask is the call's own business: the call draws, the ask does not.
                if case .chose(let option)? = record.resolution, option.isAllow { continue }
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
            case .notice(let notice):
                // A note between calls ends their run, as it ends the Mac's (`endAssistantSegment`).
                flush()
                add(.notice(notice), index)
            }
        }
        flush()
        return (rows, starts)
    }
}

/// Wording for tool rows and groups (acpmux en strings).
public struct ToolWording: Sendable {
    public init() {}

    /// The row's verb and its object. A call that failed never reads as done ("Couldn't edit",
    /// not "Edited", over the failure's red sign: I35 audit); a failed command keeps "Failed".
    public func verb(_ call: ACPToolCall) -> (verb: String, object: String?) {
        let running = call.isRunning
        func done(_ verb: String, failed: String) -> String { call.isFailed ? failed : verb }
        switch call.kind {
        case .read:
            return (running ? "Reading" : done("Read", failed: "Couldn't read"), call.locations.first.map { ($0.path as NSString).lastPathComponent } ?? strip(call.title, "Read "))
        case .edit, .fileChange:
            return (running ? "Editing" : done("Edited", failed: "Couldn't edit"), call.locations.first.map { ($0.path as NSString).lastPathComponent } ?? strip(call.title, "Edit "))
        case .delete:
            return (running ? "Deleting" : done("Deleted", failed: "Couldn't delete"), call.locations.first.map { ($0.path as NSString).lastPathComponent })
        case .move:
            return (running ? "Moving" : done("Moved", failed: "Couldn't move"), call.locations.first.map { ($0.path as NSString).lastPathComponent })
        case .search:
            return (running ? "Searching for" : done("Searched for", failed: "Couldn't search for"), call.rawInput?["pattern"]?.stringValue ?? strip(call.title, "Search "))
        case .execute:
            let verb = call.status == .pending ? "Run" : (running ? "Running" : (call.isFailed ? "Failed" : "Ran"))
            return (verb, call.command ?? call.title)
        case .fetch:
            return (running ? "Fetching" : done("Fetched", failed: "Couldn't fetch"), call.title)
        case .think:
            return ("Thought", nil)
        case .switchMode:
            return ("Switched mode", nil)
        case .other:
            return (call.title.isEmpty ? "Used a tool" : call.title, nil)
        }
    }

    private func strip(_ title: String, _ prefix: String) -> String {
        title.hasPrefix(prefix) ? String(title.dropFirst(prefix.count)) : title
    }

    public func symbol(_ call: ACPToolCall) -> String {
        if call.isFailed { return "exclamationmark.triangle.fill" }
        switch call.kind {
        case .read: return "doc.text"
        case .edit, .fileChange: return "pencil"
        case .delete: return "trash"
        case .move: return "arrow.right.doc.on.clipboard"
        case .search: return "magnifyingglass"
        case .execute: return "terminal"
        case .fetch: return "globe"
        case .think: return "brain"
        case .switchMode: return "arrow.triangle.swap"
        case .other: return "puzzlepiece.extension"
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
            // A failed edit edited nothing: it counts as a tool used, not "edited a file".
            case .edit, .fileChange, .delete, .move: add(call.isFailed ? "tool" : "edit")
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

    public func duration(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "\(Int(seconds * 1000))ms" }
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        return "\(Int(seconds) / 60)m \(Int(seconds) % 60)s"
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
        case .toolGroup(_, let calls):
            return !calls.contains(where: \.isRunning)
        case .permission(let record):
            return record.resolution != nil
        // A message just steered in: the agent is still working on it. After a note it goes on too.
        case .subagents, .steer, .notice:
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
