/// A hibernation planner's batch (a workspace switch: every pane of two workspaces reports its presence and selection in
/// one turn): inside it a neighbor refresh or a replan only records that it is wanted, and the batch's end runs each once,
/// on the state as it is then. Also counts the replans that ran and the hidden pages they read (tests, debug).
package struct ReplanBatch {
    /// Nested batches open; the outermost end runs what waited.
    package private(set) var depth = 0
    /// A neighbor refresh waits for the end.
    package var neighbors = false
    /// A replan waits for the end.
    package var replan = false
    /// A replan of the freezes alone waits for the end (a full replan covers it).
    package var freezeOnly = false
    /// Replans that ran, and the hidden pages they read in all.
    package var runs = 0
    package var visits = 0

    package init() {}

    package var isOpen: Bool { depth > 0 }

    package mutating func open() { depth += 1 }

    /// Ends one batch level; at the outermost, returns what waited and clears it (nil inside an outer batch).
    package mutating func close() -> (neighbors: Bool, replan: Bool, freezeOnly: Bool)? {
        depth -= 1
        guard depth == 0 else { return nil }
        defer { (neighbors, replan, freezeOnly) = (false, false, false) }
        return (neighbors, replan, freezeOnly)
    }
}
