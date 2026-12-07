import Foundation

/// One window's record as the daemon keeps it (`window-record-patch-v1`): its small fields (the
/// head) and its lists, the workspaces the window lists in order and the selected tab of each pane.
public struct WindowRecordImage: Equatable, Sendable {
    public var head: [String: JSONValue]
    public var workspaceKeys: [String]
    public var selectedTabs: [String: String]

    public init(head: [String: JSONValue] = [:], workspaceKeys: [String] = [], selectedTabs: [String: String] = [:]) {
        self.head = head
        self.workspaceKeys = workspaceKeys
        self.selectedTabs = selectedTabs
    }

    /// The record whole, as a daemon without patches takes it (`window_record.put {record}`, at most 64 KiB).
    public var whole: JSONValue {
        var fields = head
        fields["workspace_keys"] = .array(workspaceKeys.map { .string($0) })
        fields["selected_tabs"] = .object(selectedTabs.mapValues { .string($0) })
        return .object(fields)
    }
}

/// The patches that take a window's record from what the daemon holds to what the window is now
/// (`window_record.put {patch}`, cmux-tui `state/window_record_patch.rs`). A change of one tab or one
/// workspace is one small patch whatever the window lists: the whole record, 64 KiB at about 1,475
/// workspaces, was refused past that size and the window's record stopped changing.
public enum WindowRecordPatch {
    /// List operations in one patch. The daemon takes 1,024; a first write or one after a conflict
    /// is sent as several patches, so none holds the daemon's registry for long.
    public static let maxOperations = 250

    /// The patches from `old` (nil: the daemon has no record) to `new`, in the order to send them.
    /// Empty when nothing changed. Removes come before inserts, and each insert names the entry it
    /// goes before, which the daemon holds by then.
    public static func patches(from old: WindowRecordImage?, to new: WindowRecordImage) -> [JSONValue] {
        let old = old ?? WindowRecordImage()
        var set: [String: JSONValue] = [:]
        for (field, value) in new.head where old.head[field] != value { set[field] = value }
        let unset = old.head.keys.filter { new.head[$0] == nil }.sorted()

        var operations: [Operation] = []
        let listed = Set(new.workspaceKeys)
        operations += old.workspaceKeys.filter { !listed.contains($0) }.map { .removeKey($0) }
        operations += old.selectedTabs.keys.filter { new.selectedTabs[$0] == nil }.sorted().map { .removeTab($0) }
        operations += new.selectedTabs.filter { old.selectedTabs[$0.key] != $0.value }
            .sorted { $0.key < $1.key }.map { .setTab(pane: $0.key, tab: $0.value) }
        operations += inserts(old: old.workspaceKeys.filter { listed.contains($0) }, new: new.workspaceKeys)

        guard !set.isEmpty || !unset.isEmpty || !operations.isEmpty else { return [] }
        var patches: [JSONValue] = []
        var start = 0
        repeat {
            let chunk = operations[start..<min(start + maxOperations, operations.count)]
            var patch = Self.patch(Array(chunk))
            if start == 0 {
                if !set.isEmpty { patch["set"] = .object(set) }
                if !unset.isEmpty { patch["unset"] = .array(unset.map { .string($0) }) }
            }
            patches.append(.object(patch))
            start += maxOperations
        } while start < operations.count
        return patches
    }

    enum Operation: Equatable {
        case removeKey(String)
        case removeTab(String)
        case setTab(pane: String, tab: String)
        case insertKey(String, before: String?)
    }

    /// The inserts that turn `old` (the keys both lists hold, in the daemon's order) into `new`.
    /// The longest run of keys already in the new order stays; each other key is put before its
    /// successor, last to first, so a key's successor is in place when the key goes in.
    static func inserts(old: [String], new: [String]) -> [Operation] {
        if old == new { return [] }
        let position = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let stays = longestIncreasing(old.compactMap { position[$0] })
        var staying = Set<Int>(stays)
        var operations: [Operation] = []
        var before: String?
        for index in new.indices.reversed() {
            let key = new[index]
            if !staying.contains(index) {
                operations.append(.insertKey(key, before: before))
                staying.insert(index)
            }
            before = key
        }
        return operations
    }

    /// The values of a longest strictly increasing subsequence of `values`.
    static func longestIncreasing(_ values: [Int]) -> [Int] {
        var tails: [Int] = []  // index into `values` of the smallest tail of each length
        var previous = [Int](repeating: -1, count: values.count)
        for (index, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if values[tails[middle]] < value { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var result: [Int] = []
        var at = tails.last ?? -1
        while at >= 0 {
            result.append(values[at])
            at = previous[at]
        }
        return result.reversed()
    }

    private static func patch(_ operations: [Operation]) -> [String: JSONValue] {
        var removedKeys: [JSONValue] = []
        var inserted: [JSONValue] = []
        var removedTabs: [JSONValue] = []
        var tabs: [String: JSONValue] = [:]
        for operation in operations {
            switch operation {
            case .removeKey(let key): removedKeys.append(.string(key))
            case .removeTab(let pane): removedTabs.append(.string(pane))
            case .setTab(let pane, let tab): tabs[pane] = .string(tab)
            case .insertKey(let key, let before):
                inserted.append(.object(["key": .string(key), "before": before.map { .string($0) } ?? .null]))
            }
        }
        var patch: [String: JSONValue] = [:]
        var keys: [String: JSONValue] = [:]
        if !removedKeys.isEmpty { keys["remove"] = .array(removedKeys) }
        if !inserted.isEmpty { keys["insert"] = .array(inserted) }
        if !keys.isEmpty { patch["workspace_keys"] = .object(keys) }
        var selected: [String: JSONValue] = [:]
        if !removedTabs.isEmpty { selected["remove"] = .array(removedTabs) }
        if !tabs.isEmpty { selected["set"] = .object(tabs) }
        if !selected.isEmpty { patch["selected_tabs"] = .object(selected) }
        return patch
    }
}
