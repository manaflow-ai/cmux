import CmuxNextCompat
import CmuxNextWakeups

/// A dictionary that every row of a ``SidebarRowFeed`` may need one key of (the Priority view's read marks, the
/// Chiefs that own subagent sessions), read once outside the row trackings. A row reads its own key's cell
/// (``value(_:)``), never the dictionary: read whole inside every row's mapping, one write to it mapped every row
/// that read it again, about 1,100 agent rows for one Mark Read in a session of that size.
///
/// `read` runs under this input's own tracking, outside every row's. When what it read changes, the feed reads it
/// again before its next flush maps a row (its `flush`), compares it with the last answer, and writes
/// only the keys whose value changed: those keys' rows map again, in the same flush.
@MainActor
public final class SidebarRowSharedInput {
    private let read: () -> [String: String]
    /// One observed cell per key a row read; a write of an equal value notifies nobody.
    private let cells = ObservedMap<String, String>()
    /// The answer of the last `read`, unobserved: the next refresh compares against it.
    private var last: [String: String] = [:]
    private let tracking = SingleArmedTracking()
    /// What `read` read changed since it last ran, or it never ran.
    private(set) var stale = true
    /// Called when ``stale`` turns true (the feed schedules a flush).
    private let onStale: @MainActor () -> Void

    init(read: @escaping () -> [String: String], onStale: @escaping @MainActor () -> Void) {
        self.read = read
        self.onStale = onStale
    }

    /// The value of `key`; a row's mapping reads this, which observes that key's cell only.
    public func value(_ key: String) -> String? { cells[key] }

    /// Runs `read` again when it is stale (call outside any row's tracking) and writes the keys whose value changed.
    func refresh() {
        guard stale else { return }
        stale = false
        let next = tracking.track(shape: []) { read() } onChange: { [weak self] in
            MainDelivery().run { self?.heard() }
        }
        for (key, value) in next where last[key] != value { cells[key] = value }
        for key in last.keys where next[key] == nil { cells[key] = nil }
        last = next
    }

    private func heard() {
        guard !stale else { return }
        stale = true
        onStale()
    }
}
