#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextCompat
import Foundation

/// The flight recorder's background side (``PerfRecorder``): on one utility queue it takes the ring's new records a
/// second after the first one (or at once when the ring is half full), writes them to the launch's jsonl (rotated at
/// ``fileLimit``, older launches pruned to ``directoryLimit``) and keeps the newest ``historyCapacity`` for
/// `debug.perf`. Nothing here runs on the main thread; the main thread only schedules a take, once per batch.
nonisolated final class PerfStore: Sendable {
    /// A launch's file is rotated once past this (one older part is kept).
    static let fileLimit: UInt64 = 10 * 1024 * 1024
    /// Older launches' files are pruned, oldest first, to this total at each start (with the current launch's two
    /// parts, the folder stays under about 50 MB).
    static let directoryLimit: UInt64 = 30 * 1024 * 1024
    /// Records `debug.perf` reads (the jsonl keeps every one).
    static let historyCapacity = 65_536

    private let queue = DispatchQueue(label: "com.cmuxterm.app.next.perf-recorder", qos: .utility)
    private let state = Mutex(State())
    /// The recorder's ring: appended to on any thread (``PerfRecorder``), taken only on this store's queue.
    let ring: Mutex<PerfRing>

    init(capacity: Int) {
        ring = Mutex(PerfRing(capacity: capacity))
    }

    struct State: Sendable {
        var file: PerfFile?
        var labels: [String] = [""]
        var history: [PerfEvent] = []
        var historyWritten = 0
        var armed = false
        var takes = 0
        var written: UInt64 = 0
        var lost: UInt64 = 0
    }

    /// Opens the launch's file off the main thread.
    func open(directory: URL, launch: String, header: [String: String]) {
        queue.async { [self] in
            let file = PerfFile(directory: directory, launch: launch, header: header)
            state.withLock { $0.file = file }
        }
    }

    /// After an append: take the ring in a second (`arm`, once per batch) or now (half full).
    func wake(_ wake: PerfRing.Wake) {
        switch wake {
        case .arm:
            queue.async { [self] in
                guard state.withLock({ state in
                    defer { state.armed = true }
                    return !state.armed
                }) else { return }
                // wakeup-allow: one take a second after a batch's first record; an idle app records nothing and arms none
                // concurrency-allow: the recorder's own utility queue, never the main thread; one deadline at a time.
                queue.asyncAfter(deadline: .now() + 1) { [self] in drain() }
            }
        case .now:
            queue.async { [self] in drain() }
        }
    }

    /// Takes the ring and writes what it held (on the queue: the only place a take runs).
    private func drain() {
        ingest(ring.withLock { $0.take() })
    }

    /// Writes `batch` to the file and the history (on the queue).
    private func ingest(_ batch: PerfBatch) {
        state.withLock { state in
            state.armed = false
            state.takes += 1
            state.written = batch.written
            state.lost = batch.lost
            if !batch.labels.isEmpty {
                if state.labels.count == batch.firstLabel {
                    state.labels += batch.labels
                } else {
                    // Labels are handed over once, in order; a gap would misname every later record.
                    state.labels = Array(state.labels.prefix(batch.firstLabel)) + batch.labels
                }
            }
            guard !batch.events.isEmpty else { return }
            if var file = state.file {
                var text = ""
                text.reserveCapacity(batch.events.count * 120)
                for event in batch.events {
                    PerfLine.append(event, labels: state.labels, to: &text)
                    text.append("\n")
                }
                file.append(Data(text.utf8))
                state.file = file
            }
            for event in batch.events {
                if state.history.count < Self.historyCapacity {
                    state.history.append(event)
                } else {
                    state.history[state.historyWritten % Self.historyCapacity] = event
                }
                state.historyWritten += 1
            }
        }
    }

    /// `milliseconds` in ns, at most `upTo` (the uptime): a span past it, past `UInt64` or infinite means every
    /// record, never a trap or a wrap; a negative span or NaN means none.
    static func span(milliseconds: Double, upTo now: UInt64) -> UInt64 {
        let nanoseconds = max(0, milliseconds) * 1_000_000
        return nanoseconds < Double(now) ? min(now, UInt64(nanoseconds)) : now
    }

    /// The `debug.perf` answer: takes the ring first, so the newest records are in it. Every take runs on the queue, so
    /// batches (and the labels each hands over once) are ingested in the order they were taken.
    func report(on: Bool, sinceMilliseconds: Double?, kinds: Set<String>?, summaryOnly: Bool) async -> Data {
        await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            queue.async { [self] in
                drain()
                let data = state.withLock { state -> Data in
                    let ordered = state.history.count < Self.historyCapacity ? state.history
                        : Array(state.history[(state.historyWritten % Self.historyCapacity)...])
                            + state.history[..<(state.historyWritten % Self.historyCapacity)]
                    let now = DispatchTime.now().uptimeNanoseconds
                    let from = sinceMilliseconds.map { now - Self.span(milliseconds: $0, upTo: now) } ?? 0
                    let window = ordered.filter { $0.time >= from }
                    var answer: [String: Any] = [
                        "on": on, "compiled_in": true,
                        "path": state.file?.current.path as Any? ?? NSNull(),
                        "older_path": state.file?.older.path as Any? ?? NSNull(),
                        "ring": ["capacity": PerfRecorder.ringCapacity, "written": state.written, "lost": state.lost,
                                 "takes": state.takes, "file_bytes": state.file?.bytes ?? 0,
                                 "write_errors": state.file?.errors ?? 0],
                        "window": ["events": window.count, "kept": ordered.count,
                                   "from_ms_ago": window.first.map { Double(now - min(now, $0.time)) / 1_000_000 } ?? 0],
                        "summary": PerfSummary(events: window, labels: state.labels, now: now).json(),
                    ]
                    if !summaryOnly {
                        let shown = window.filter { kinds?.contains(PerfLine.kindName($0.kind)) ?? true }.suffix(2_000)
                        answer["events"] = shown.map { PerfLine.object($0, labels: state.labels, now: now) }
                    }
                    return (try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys])) ?? Data("{}".utf8)
                }
                done.resume(returning: data)
            }
        }
    }
}
#endif
