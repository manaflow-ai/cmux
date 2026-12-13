/// Numbers values so that equal values get the same key and unequal values different ones, in the order first seen,
/// as a dictionary keyed by the values does, but hashing only each value's `id`: values are looked up under their id
/// and compared with `==`. A sidebar row's value is 50 fields and its strings; hashing each row of a list by its
/// whole value to find the few that changed was the cost of the list (83 to 91 ms stalls in a 1,451-workspace
/// session, in `Hasher` and `String` hashing under `RustSidebarSections.init`), while `==` of an unchanged row and
/// its copy ends at shared storage.
nonisolated struct ExactKeys<Value: Identifiable & Equatable> {
    private var seen: [Value.ID: [(value: Value, key: Int)]] = [:]
    /// The keys given so far.
    private(set) var count = 0

    /// The key of `value`: the one an equal value got, else the next number.
    mutating func key(_ value: Value) -> Int {
        if let key = seen[value.id]?.first(where: { $0.value == value })?.key { return key }
        defer { count += 1 }
        seen[value.id, default: []].append((value, count))
        return count
    }
}
