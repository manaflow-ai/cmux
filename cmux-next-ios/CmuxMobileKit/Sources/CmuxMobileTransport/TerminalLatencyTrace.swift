// DEBUG and Demo builds only: the terminal latency bench's timestamps are never compiled into Production.
#if DEBUG
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Timestamps along one terminal's keystroke and output path, for the terminal latency bench
/// (`TerminalLatencyBench`, `-cmux-mobile-demo terminal-bench`; pair-e2e's `terminal_bench_leg`).
///
/// Off unless the app runs with `-CmuxMobileLatencyTrace`: every hook is then one `Bool` read. On, each
/// hook appends one ``Event`` (stage, uptime, bytes) while the bench records. The bench reads the events
/// back and pairs them: a keystroke's echo is the first event of each stage after the key, in path order.
///
/// Stages, in path order:
/// - ``Stage/drain``: the session's input drain took the key (main actor, one turn after `send`).
/// - ``Stage/written``: its `send` request was handed to the link (the FFI write returned).
/// - ``Stage/rx``: the watched attach channel received a chunk holding an `output` event (FFI read returned).
/// - ``Stage/parsed``: an `output` event was decoded off the main thread (JSON, base64).
/// - ``Stage/main``: the decoded output reached the session on the main actor.
/// - ``Stage/fed``: the screen handed a batch to Ghostty (after its frame pacing).
/// - ``Stage/gparsed``: Ghostty parsed that batch (back on the main actor, a draw requested).
/// - ``Stage/present``: a frame was presented (the Core Animation transaction that shows it).
public final class TerminalLatencyTrace: @unchecked Sendable {
    public enum Stage: String, Sendable, CaseIterable {
        case drain, written, rx, parsed, main, fed, gparsed, present
    }

    public struct Event: Sendable {
        public let stage: Stage
        /// Seconds of ``TerminalLatencyTrace/now()``.
        public let time: Double
        public let bytes: Int
        /// How many of the bench's probe bytes (`~`) the event's bytes hold: the k-th key the bench
        /// typed is in the event where a stage's running count reaches k, even when echoes overlap.
        public let probes: Int
        /// Frame marks in the event's bytes (`ESC ] 7777 ; <ms since 1970> BEL`, the bench's redraw program).
        public let marks: [Int64]
    }

    public static let isEnabled = CommandLine.arguments.contains("-CmuxMobileLatencyTrace")
    public static let shared = TerminalLatencyTrace()
    /// The probe byte the bench types during a flood (no flood workload prints it).
    public static let probeByte: UInt8 = 0x7E
    /// At most this many events per recording (about 25 MB).
    public static let cap = 400_000

    /// Running totals of one stage in the recording, cheap to read while it goes on (the bench paces its keys
    /// on them; a copy of every event on each poll would slow the main actor it measures).
    public struct Tally: Sendable {
        public var count = 0
        public var probes = 0
        public var marks = 0
        public var bytes = 0
        /// The uptime of the stage's last event (0: none yet).
        public var last: Double = 0
    }

    private let lock = NSLock()
    private var events: [Event] = []
    private var tallies: [Stage: Tally] = [:]
    private var recording = false
    private var watched: ObjectIdentifier?
    private var tracedSession: ObjectIdentifier?

    /// The clock every stage and the bench use: `mach_absolute_time` in seconds (as `CACurrentMediaTime`);
    /// the monotonic clock where the kit's portable tests run (Linux).
    @inline(__always) public static func now() -> Double {
        #if canImport(Darwin)
        return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
        #else
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
        #endif
    }

    /// Starts a recording (events since the last are dropped).
    public func start() {
        lock.withLock {
            events.removeAll(keepingCapacity: true)
            tallies = [:]
            recording = true
        }
    }

    /// Ends the recording and returns its events, oldest first.
    public func stop() -> [Event] {
        lock.withLock {
            recording = false
            defer { events.removeAll() }
            return events
        }
    }

    /// The events so far (the recording goes on).
    public func snapshot() -> [Event] { lock.withLock { events } }

    /// One stage's totals so far.
    public func tally(_ stage: Stage) -> Tally { lock.withLock { tallies[stage] ?? Tally() } }

    /// The terminal session the bench traces (its screen's hooks and its own), and its attach channel,
    /// whose received chunks count as ``Stage/rx``.
    public func trace(session: AnyObject?, channel: AnyObject?) {
        lock.withLock {
            tracedSession = session.map(ObjectIdentifier.init)
            watched = channel.map(ObjectIdentifier.init)
        }
    }

    /// The traced session attached again, on `channel`.
    public func attached(session: AnyObject, channel: AnyObject) {
        guard Self.isEnabled else { return }
        lock.withLock {
            if tracedSession == ObjectIdentifier(session) { watched = ObjectIdentifier(channel) }
        }
    }

    /// `channel` is the traced session's attach channel, and a recording is on.
    public func isWatched(_ channel: ObjectIdentifier) -> Bool {
        guard Self.isEnabled else { return false }
        return lock.withLock { recording && watched == channel }
    }

    /// `session` is the traced one, and a recording is on.
    public func isTraced(_ session: AnyObject) -> Bool {
        guard Self.isEnabled else { return false }
        let id = ObjectIdentifier(session)
        return lock.withLock { recording && tracedSession == id }
    }

    @inline(__always) public static func hit(_ stage: Stage, bytes: Int = 0) {
        guard isEnabled else { return }
        shared.append(Event(stage: stage, time: now(), bytes: bytes, probes: 0, marks: []))
    }

    /// A stage that carries terminal bytes: records their size, their probe bytes and any frame marks.
    @inline(__always) public static func hit(_ stage: Stage, data: Data) {
        guard isEnabled else { return }
        let time = now()
        shared.append(Event(stage: stage, time: time, bytes: data.count, probes: probes(data), marks: frameMarks(data)))
    }

    static func probes(_ data: Data) -> Int {
        data.withUnsafeBytes { raw in raw.reduce(0) { $1 == probeByte ? $0 + 1 : $0 } }
    }

    private func append(_ event: Event) {
        lock.withLock {
            guard recording, events.count < Self.cap else { return }
            events.append(event)
            var tally = tallies[event.stage] ?? Tally()
            tally.count += 1
            tally.probes += event.probes
            tally.marks += event.marks.count
            tally.bytes += event.bytes
            tally.last = event.time
            tallies[event.stage] = tally
        }
    }

    /// `ESC ] 7777 ; DIGITS BEL` marks in `data`, in order.
    static func frameMarks(_ data: Data) -> [Int64] {
        let prefix: [UInt8] = [0x1B, 0x5D, 0x37, 0x37, 0x37, 0x37, 0x3B]
        var marks: [Int64] = []
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var index = 0
            while index + prefix.count < count {
                guard let hit = memchr(base + index, 0x1B, count - index) else { break }
                let at = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                var matches = at + prefix.count < count
                var offset = 1
                while matches, offset < prefix.count {
                    matches = base[at + offset] == prefix[offset]
                    offset += 1
                }
                guard matches else {
                    index = at + 1
                    continue
                }
                var cursor = at + prefix.count
                var value: Int64 = 0
                var digits = 0
                while cursor < count, base[cursor] >= 0x30, base[cursor] <= 0x39, digits < 18 {
                    value = value * 10 + Int64(base[cursor] - 0x30)
                    cursor += 1
                    digits += 1
                }
                if digits > 0, cursor < count, base[cursor] == 0x07 { marks.append(value) }
                index = cursor
            }
        }
        return marks
    }
}
#endif
