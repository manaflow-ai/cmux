import CmuxNextCompat
package import Foundation

/// One fact about a path (its canonical form, whether it is a folder) remembered for main-thread
/// readers (#79699). The read is a `realpath`, a `getattrlist` per path component or a `stat`: up to
/// 1144 ms on the main thread of a loaded Mac (cmux NEXT Nightly, 2026-12-10), where the same paths
/// were read again on every frame check and every `terminalFolder` read.
///
/// A known answer is given without touching the disk; one older than ``lifetime`` is still given and
/// a read off the main thread refreshes it. Only a path never read is read on the calling thread
/// (``value(_:)``), through the blocking detector's seam, so a cold main-thread read is still named
/// in Debug and Nightly; ``resolve(_:)`` warms paths off the main thread before main-actor code
/// needs them (a frame's path check, a new terminal).
package nonisolated final class PathFacts<Value: Sendable>: Sendable {
    /// What is known about a path without touching the disk.
    package enum Lookup: Sendable {
        case known(Value)
        case unknown
    }

    /// How long an answer stands before a lookup refreshes it.
    package let lifetime: TimeInterval
    /// The most paths kept; past it the oldest half goes.
    package let capacity: Int
    private let read: @Sendable (String) -> Value
    private let now: @Sendable () -> TimeInterval
    private let state = Mutex(State())

    private struct Entry {
        var value: Value
        var learned: TimeInterval
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var reading: Set<String> = []
    }

    /// - Parameters:
    ///   - lifetime: How long an answer stands before a lookup refreshes it.
    ///   - capacity: The most paths kept.
    ///   - now: The clock (seconds); tests pass their own.
    ///   - read: The disk read, run off the main thread only.
    package init(lifetime: TimeInterval = 30, capacity: Int = 512,
                 now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                 read: @escaping @Sendable (String) -> Value) {
        self.lifetime = lifetime
        self.capacity = max(capacity, 1)
        self.now = now
        self.read = read
    }

    /// What is known about `path`, without touching the disk. A path not known, or known for over
    /// ``lifetime``, starts one read off the main thread (never two at once for one path).
    package func lookup(_ path: String) -> Lookup {
        let time = now()
        let (entry, start) = state.withLock { state -> (Entry?, Bool) in
            let entry = state.entries[path]
            let fresh = entry.map { time - $0.learned < lifetime } ?? false
            guard !fresh, !state.reading.contains(path) else { return (entry, false) }
            state.reading.insert(path)
            return (entry, true)
        }
        if start {
            Task.detached(priority: .utility) { [self] in _ = learn(path) }
        }
        return entry.map { .known($0.value) } ?? .unknown
    }

    /// `path`'s fact: what is known (refreshed off the main thread when old), else read now on this
    /// thread (the first read of a path; the detector records it on the main thread).
    package func value(_ path: String) -> Value {
        if case .known(let value) = lookup(path) { return value }
        return learn(path)
    }

    /// `path`'s fact when known, never touching the disk on this thread; nil when not read yet (its
    /// read starts off the main thread).
    package func known(_ path: String) -> Value? {
        if case .known(let value) = lookup(path) { return value }
        return nil
    }

    /// `path`'s fact read now, off the main thread, and remembered.
    @concurrent package func resolve(_ path: String) async -> Value {
        learn(path)
    }

    /// Each of `paths` read now, off the main thread, and remembered.
    @concurrent package func resolve(_ paths: [String]) async {
        for path in Set(paths) { _ = learn(path) }
    }

    /// Reads `path` on this thread and remembers it. Touches the disk: never on the main thread
    /// (``resolve(_:)`` and ``lookup(_:)`` call it off it).
    func learn(_ path: String) -> Value {
        let value = read(path)
        let time = now()
        state.withLock { state in
            state.reading.remove(path)
            if state.entries[path] == nil, state.entries.count >= capacity {
                let oldest = state.entries.sorted { $0.value.learned < $1.value.learned }.prefix(max(capacity / 2, 1))
                for (key, _) in oldest { state.entries[key] = nil }
            }
            state.entries[path] = Entry(value: value, learned: time)
        }
        return value
    }

    /// Forgets every path (tests, and a folder the app itself just moved).
    package func forget() {
        state.withLock { $0.entries.removeAll() }
    }
}
