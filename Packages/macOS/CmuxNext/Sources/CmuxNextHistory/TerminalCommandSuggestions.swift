public import Foundation

/// A repeated, successful command that can be reviewed as a reusable action.
public nonisolated struct TerminalCommandSuggestion: Hashable, Identifiable, Sendable {
    public let machine: String
    public let command: String
    public let cwd: String
    public let count: Int
    public let lastRunAt: Date

    public var id: String { TerminalCommandSuggestionStore.key(machine: machine, cwd: cwd, command: command) }

    public init(machine: String, command: String, cwd: String, count: Int, lastRunAt: Date) {
        self.machine = machine
        self.command = command
        self.cwd = cwd
        self.count = count
        self.lastRunAt = lastRunAt
    }
}

/// In-memory frequency store for the first command-action dogfood slice.
/// The daemon remains the durable source of command rows; this is a bounded
/// projection rebuilt after refresh and never sent to analytics or models.
public nonisolated struct TerminalCommandSuggestionStore: Sendable {
    public struct Policy: Sendable, Hashable {
        public var minimumCount: Int
        public var maximumRecords: Int
        public var maximumSuggestions: Int

        public init(minimumCount: Int = 3, maximumRecords: Int = 1_000, maximumSuggestions: Int = 20) {
            self.minimumCount = max(1, minimumCount)
            self.maximumRecords = max(1, maximumRecords)
            self.maximumSuggestions = max(1, maximumSuggestions)
        }
    }

    private struct HeapEntry: Sendable {
        var startedAt: TimeInterval
        var key: String
    }

    public let policy: Policy
    private var records: [String: TerminalCommand] = [:]
    private var evictionHeap: [HeapEntry] = []
    private var dismissed: Set<String> = []
    private var clearedThrough: Date?

    public init(policy: Policy = Policy()) { self.policy = policy }

    public mutating func replace(_ commands: [TerminalCommand]) {
        records.removeAll(keepingCapacity: true)
        evictionHeap.removeAll(keepingCapacity: true)
        let cap = min(commands.count, policy.maximumRecords)
        records.reserveCapacity(cap)
        evictionHeap.reserveCapacity(cap)
        let threshold = clearedThrough
        for command in commands where Self.isEligible(command)
            && (threshold.map { command.startedAt > $0 } ?? true) {
            let key = command.qualifiedID
            let startedAt = command.startedAt.timeIntervalSinceReferenceDate
            if records.count < policy.maximumRecords {
                records[key] = command
                heapPush(HeapEntry(startedAt: startedAt, key: key))
            } else if records[key] != nil {
                records[key] = command
                heapPush(HeapEntry(startedAt: startedAt, key: key))
            } else {
                pruneStaleHeapHead()
                if let oldest = evictionHeap.first, startedAt > oldest.startedAt {
                    records[key] = command
                    heapPush(HeapEntry(startedAt: startedAt, key: key))
                    evictOneOldest()
                }
            }
        }
        compactHeapIfNeeded()
    }

    public mutating func record(_ command: TerminalCommand) {
        guard Self.isEligible(command), clearedThrough.map({ command.startedAt > $0 }) ?? true else { return }
        let key = command.qualifiedID
        let startedAt = command.startedAt.timeIntervalSinceReferenceDate
        records[key] = command
        heapPush(HeapEntry(startedAt: startedAt, key: key))
        while records.count > policy.maximumRecords {
            evictOneOldest()
        }
        compactHeapIfNeeded()
    }

    /// Exact machine and directory scope, ranked by frequency and recency.
    public func suggestions(machine: String, cwd: String) -> [TerminalCommandSuggestion] {
        guard !machine.isEmpty, !cwd.isEmpty else { return [] }
        var counts: [String: (count: Int, lastRunAt: Date)] = [:]
        for record in records.values where record.machine == machine && record.cwd == cwd {
            guard let command = record.command else { continue }
            if let idx = counts.index(forKey: command) {
                counts.values[idx].count &+= 1
                if record.startedAt > counts.values[idx].lastRunAt {
                    counts.values[idx].lastRunAt = record.startedAt
                }
            } else {
                counts[command] = (1, record.startedAt)
            }
        }
        guard !counts.isEmpty else { return [] }
        let minCount = policy.minimumCount
        let hasDismissed = !dismissed.isEmpty
        var results: [TerminalCommandSuggestion] = []
        for (command, stats) in counts where stats.count >= minCount {
            if hasDismissed && dismissed.contains(Self.key(machine: machine, cwd: cwd, command: command)) {
                continue
            }
            results.append(TerminalCommandSuggestion(
                machine: machine,
                command: command,
                cwd: cwd,
                count: stats.count,
                lastRunAt: stats.lastRunAt
            ))
        }
        results.sort {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.lastRunAt != $1.lastRunAt { return $0.lastRunAt > $1.lastRunAt }
            return $0.command < $1.command
        }
        if results.count > policy.maximumSuggestions {
            results.removeLast(results.count - policy.maximumSuggestions)
        }
        return results
    }

    public mutating func dismiss(_ suggestion: TerminalCommandSuggestion) { dismissed.insert(suggestion.id) }

    public mutating func clear() {
        var latest: Date?
        for record in records.values {
            if let current = latest {
                if record.startedAt > current { latest = record.startedAt }
            } else {
                latest = record.startedAt
            }
        }
        clearedThrough = latest ?? Date()
        records.removeAll(keepingCapacity: true)
        evictionHeap.removeAll(keepingCapacity: true)
        dismissed.removeAll(keepingCapacity: true)
    }

    /// Returns a reviewed cmux.json fragment. It is a preview only; callers
    /// must ask before writing it to a configuration file.
    public func exportAction(_ suggestion: TerminalCommandSuggestion, name: String? = nil) -> String {
        let actionName = name.flatMap(Self.actionName) ?? Self.actionName(suggestion.command) ?? "suggested-action"
        let title = "Run \(suggestion.command)"
        let command = "cd -- \(Self.shellQuote(suggestion.cwd)) && \(suggestion.command)"
        return """
        {
          "actions": {
            "\(Self.jsonQuote(actionName))": {
              "type": "command",
              "title": "\(Self.jsonQuote(title))",
              "command": "\(Self.jsonQuote(command))",
              "target": "newTabInCurrentPane"
            }
          }
        }
        """
    }

    /// Unknown results, leading-space entries, likely secrets, and risky
    /// destructive/network patterns never qualify.
    public static func isEligible(_ command: TerminalCommand) -> Bool {
        TerminalCommandEligibility.isEligible(command)
    }

    /// Credentials passed as arguments rather than `key=value`: a credential flag with its value
    /// (`--password X`, `--token=X`), `-u`/`--user` with `user:password` (curl), the user empty too
    /// (`-u :pw`), and a MySQL or MariaDB client's password glued to `-p` (`mysql -pSECRET`,
    /// `/usr/bin/mysqldump -pSECRET`), quoted too: the client's name (`"/usr/bin/mysql" -pX`, `sh -c
    /// 'mysql -pX'`) or the flag (`mysql '-pX'`). A bare `-p` (`mkdir -p x`) stays allowed.
    static let credentialArgumentPatterns = [
        #"(?:^|\s)--?(?:password|passwd|pass|token|auth-token|access-token|secret|client-secret|private-key)(?:[=\s]|$)"#,
        #"(?:^|\s)(?:-u|--user)(?:\s+|=)?['"]?[^\s:'"]*:\S"#,
        #"(?:^|[\s;&|('"])(?:[^\s'"]*/)?(?:mysql|mariadb)[\w-]*['"]?\s(?:.*[\s'"])?-p\S"#,
    ]

    fileprivate static func key(machine: String, cwd: String, command: String) -> String {
        [machine, cwd, command].joined(separator: "\u{0}")
    }

    private mutating func heapPush(_ entry: HeapEntry) {
        evictionHeap.append(entry)
        var child = evictionHeap.count &- 1
        while child > 0 {
            let parent = (child &- 1) >> 1
            if evictionHeap[child].startedAt < evictionHeap[parent].startedAt {
                evictionHeap.swapAt(child, parent)
                child = parent
            } else {
                break
            }
        }
    }

    @discardableResult
    private mutating func heapPop() -> HeapEntry? {
        guard !evictionHeap.isEmpty else { return nil }
        let top = evictionHeap[0]
        if evictionHeap.count == 1 {
            evictionHeap.removeLast()
            return top
        }
        evictionHeap[0] = evictionHeap.removeLast()
        var parent = 0
        let count = evictionHeap.count
        while (parent << 1) &+ 1 < count {
            let left = (parent << 1) &+ 1
            let right = left &+ 1
            var smallest = left
            if right < count && evictionHeap[right].startedAt < evictionHeap[left].startedAt {
                smallest = right
            }
            if evictionHeap[smallest].startedAt < evictionHeap[parent].startedAt {
                evictionHeap.swapAt(parent, smallest)
                parent = smallest
            } else {
                break
            }
        }
        return top
    }

    private mutating func pruneStaleHeapHead() {
        while let head = evictionHeap.first {
            if let live = records[head.key], live.startedAt.timeIntervalSinceReferenceDate == head.startedAt {
                return
            }
            _ = heapPop()
        }
    }

    private mutating func evictOneOldest() {
        while let head = heapPop() {
            if let live = records[head.key], live.startedAt.timeIntervalSinceReferenceDate == head.startedAt {
                records.removeValue(forKey: head.key)
                return
            }
        }
    }

    private mutating func compactHeapIfNeeded() {
        guard evictionHeap.count > max(policy.maximumRecords * 2, 64) else { return }
        evictionHeap.removeAll(keepingCapacity: true)
        for (key, command) in records {
            heapPush(HeapEntry(startedAt: command.startedAt.timeIntervalSinceReferenceDate, key: key))
        }
    }

    private static func actionName(_ raw: String) -> String? {
        let slug = String(raw.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .split(separator: "-").joined(separator: "-"))
        guard !slug.isEmpty else { return nil }
        return "suggested-\(slug.prefix(48))"
    }

    private static func shellQuote(_ text: String) -> String {
        "'\(text.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func jsonQuote(_ text: String) -> String {
        let needsEscape = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            for b in buf {
                if b < 0x20 || b == 0x22 || b == 0x5C { return true }
            }
            return false
        } ?? true
        guard needsEscape else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count + 8)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0C: result += "\\f"
            case 0x0D: result += "\\r"
            case 0x00...0x1F:
                let hex = String(scalar.value, radix: 16)
                result += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
