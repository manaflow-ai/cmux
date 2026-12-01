/// One daemon list as an order memo keys it: each workspace model by identity, with the key its personal row names.
struct PersonalOrderInput: Equatable {
    let model: ObjectIdentifier
    let key: String
}

/// A daemon list's personal order, kept until personal state or the list changes (``PersonalStore/ordered(_:session:)``).
struct PersonalOrderMemo {
    let input: [PersonalOrderInput]
    let output: [WorkspaceModel]
}

extension PersonalStore {
    /// `list` (workspaces of `session`, one daemon's) in personal order: rowed ones by personal position, then the rest
    /// in daemon order. Computed once per change: kept per session until the personal list is set again or `list`
    /// changes (its models or their keys), so a sidebar pass that changes neither compares the list and hashes nothing.
    /// Leo's 649-machine NIGHTLY spent 144 of 844 main-thread samples hashing workspace keys in this walk, on every
    /// pass, for every machine (2026-11-29). Reads `workspaces` (observed as before) and each workspace's key.
    public func ordered(_ list: [WorkspaceModel], session: String) -> [WorkspaceModel] {
        _ = workspaces
        let input = list.map { PersonalOrderInput(model: ObjectIdentifier($0), key: $0.key?.rawValue ?? $0.id) }
        if let memo = orderMemos[session], memo.input == input { return memo.output }
        let output = Self.order(list, rows: workspaces(session: session), orderedRows: workspacesInOrder(session: session))
        orderMemos[session] = PersonalOrderMemo(input: input, output: output)
        orderBuilds &+= 1
        return output
    }

    /// Rowed workspaces by personal position, then the rest in daemon order. `orderedRows` is sorted once when personal
    /// state changes; walking it is O(n), instead of reading each tracked workspace key in an O(n log n) comparator
    /// (260-280 ms per reconcile at 1,000 workspaces).
    public static func order(_ workspaces: [WorkspaceModel], rows: [String: PersonalWorkspace],
                             orderedRows: [PersonalWorkspace]) -> [WorkspaceModel] {
        guard !workspaces.isEmpty else { return [] }
        let rowKey = { (workspace: WorkspaceModel) in workspace.key?.rawValue ?? workspace.id }
        var byKey = Dictionary(workspaces.map { (rowKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var ordered: [WorkspaceModel] = []
        ordered.reserveCapacity(workspaces.count)
        for personal in orderedRows {
            let key = personal.workspaceKey.rawValue
            guard let row = rows[key], row == personal, seen.insert(key).inserted, let workspace = byKey.removeValue(forKey: key) else { continue }
            ordered.append(workspace)
        }
        // Rows with no personal position retain the daemon's order.
        ordered.append(contentsOf: workspaces.filter { byKey[rowKey($0)] != nil })
        return ordered
    }
}
