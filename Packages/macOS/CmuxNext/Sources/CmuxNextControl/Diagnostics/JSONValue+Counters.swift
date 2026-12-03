public import CmuxNextSettings

public extension JSONValue {
    /// This object with `counters` added as integer fields (a probe's reply plus another module's counters, such as
    /// the daemon reader pool's in `perf.layout_counters`). Not an object: unchanged.
    func addingCounters(_ counters: [String: Int]) -> JSONValue {
        guard case .object(var fields) = self else { return self }
        for (key, value) in counters { fields[key] = JSONValue(value) }
        return .object(fields)
    }
}
