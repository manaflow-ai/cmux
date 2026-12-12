#if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin)
// The inlinable meter below calls pthread_main_np() and the uptime clock, so Darwin is a public import here.
public import Darwin
#endif

/// Runs `body`, one Swift->Rust bridge call of `op`, and in the builds with the blocking detector (Debug, bench,
/// Nightly) times it when it runs on the main thread: a call over ``BridgeMainCalls/slowNanos`` (1 ms) is
/// recorded under its op name for `debug.blocking`'s `bridge` list (RFD 0226, section 2, "Runtime, like
/// `ScopedBlockingCall`": "the bridge entry times each call made on main and records any call over 1 ms to
/// `debug.blocking` under its op name"). This is the meter that orders the main-thread migration by
/// measurement instead of by reading code.
///
/// Off the main thread it is one `pthread_main_np()` call and `body`; on it, two uptime clock reads and a
/// compare; `op` is only evaluated for a slow call. In Release it is `body`.
///
/// ```swift
/// let status = bridgeCall("home." + op) { cmux_home_call(...) }
/// ```
///
/// - Parameters:
///   - op: The op's name as the bridge knows it (`home.inbox.sections`, `sidebar.apply`).
///   - body: The FFI call.
/// - Returns: What `body` returns.
/// - Throws: What `body` throws.
@inlinable @inline(__always)
public func bridgeCall<Result, Failure: Error>(
    _ op: @autoclosure () -> String, _ body: () throws(Failure) -> Result
) throws(Failure) -> Result {
    #if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin)
    guard BlockingViolationTable.isEnabledForProcess && pthread_main_np() != 0 else { return try body() }
    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    defer {
        let elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- start
        if elapsed > BridgeMainCalls.slowNanos { BridgeMainCalls.recordSlow(op(), nanos: elapsed) }
    }
    return try body()
    #else
    return try body()
    #endif
}

/// Runs `body`, one call of a `blocking`-class bridge op: one that may wait on a lock, a file, the Keychain or the
/// network, so it belongs off the main thread (RFD 0226, section 2: its Swift wrapper is `async` and runs on no
/// caller's actor). In the builds with the blocking detector (Debug, bench, Nightly) a call that runs on the main
/// thread anyway is recorded under its op name for `debug.blocking`'s `bridge` list whatever its time ("A
/// `blocking`-class op reached on main is recorded whatever its time"). Off the main thread it is one
/// `pthread_main_np()` call and `body`; in Release it is `body`.
///
/// ```swift
/// let code = blockingBridgeCall("keychain.bounded") { cmux_keychain_bounded(...) }
/// ```
///
/// - Parameters:
///   - op: The op's name as the bridge knows it (`keychain.bounded`).
///   - body: The FFI call.
/// - Returns: What `body` returns.
/// - Throws: What `body` throws.
@inlinable @inline(__always)
public func blockingBridgeCall<Result, Failure: Error>(
    _ op: @autoclosure () -> String, _ body: () throws(Failure) -> Result
) throws(Failure) -> Result {
    #if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin)
    guard pthread_main_np() != 0 else { return try body() }
    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    defer { BridgeMainCalls.recordSlow(op(), nanos: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- start) }
    return try body()
    #else
    return try body()
    #endif
}

/// One bridge op that took over 1 ms on the main thread, or a `blocking`-class op that ran there at all
/// (``blockingBridgeCall(_:_:)``), as `debug.blocking` lists it.
public struct BridgeMainCall: Sendable, Equatable {
    /// The op's name.
    public var op: String
    /// Calls on the main thread over 1 ms (any call, for a `blocking` op) since launch (or
    /// ``BlockingDetector/resetCounts()``).
    public var slowCalls: Int
    /// Their summed time, in nanoseconds.
    public var totalNanos: UInt64
    /// The longest one, in nanoseconds.
    public var maxNanos: UInt64

    /// Makes the value from its parts.
    public init(op: String, slowCalls: Int, totalNanos: UInt64, maxNanos: UInt64) {
        self.op = op
        self.slowCalls = slowCalls
        self.totalNanos = totalNanos
        self.maxNanos = maxNanos
    }
}

/// The slow main-thread bridge calls (``bridgeCall(_:_:)``), by op. Bounded to ``opLimit`` ops per launch;
/// past it a slow call only counts in ``overflow``.
public struct BridgeMainCalls {
    public init() {}
    /// The main-thread time over which a bridge call is recorded (RFD 0226: 1 ms).
    public static let slowNanos: UInt64 = 1_000_000
    /// The most ops recorded per launch.
    static let opLimit = 256

    #if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin)
    /// Records one slow call, or any call of a `blocking` op (main thread only), in the active blocking table's bridge table
    /// (``BlockingViolationTable/bridge``: the process's, or a test's own through ``BlockingViolationTable/scoped``).
    @usableFromInline @inline(never)
    static func recordSlow(_ op: String, nanos: UInt64) {
        BlockingViolationTable.active.bridge.record(op, nanos: nanos)
    }
    #endif
}

#if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin)
/// The slow bridge calls one process (or one test) recorded, by op.
final class BridgeMainCallTable: Sendable {
    private struct State {
        var ops: [String: BridgeMainCall] = [:]
        var overflow = 0
    }

    private let state = Mutex(State())

    init() {}

    func record(_ op: String, nanos: UInt64) {
        state.withLock { state in
            if var entry = state.ops[op] {
                entry.slowCalls += 1
                entry.totalNanos &+= nanos
                entry.maxNanos = max(entry.maxNanos, nanos)
                state.ops[op] = entry
            } else if state.ops.count < BridgeMainCalls.opLimit {
                state.ops[op] = BridgeMainCall(op: op, slowCalls: 1, totalNanos: nanos, maxNanos: nanos)
            } else {
                state.overflow += 1
            }
        }
    }

    /// The ops with a slow call since the last reset, most main-thread time first.
    var calls: [BridgeMainCall] {
        state.withLock { state in
            state.ops.values.filter { $0.slowCalls > 0 }.sorted { ($0.totalNanos, $1.op) > ($1.totalNanos, $0.op) }
        }
    }

    /// Slow calls of ops past ``BridgeMainCalls/opLimit``.
    var overflow: Int { state.withLock { $0.overflow } }

    /// Zeroes the counts; the ops stay known.
    func resetCounts() {
        state.withLock { state in
            for key in Array(state.ops.keys) {
                state.ops[key] = BridgeMainCall(op: key, slowCalls: 0, totalNanos: 0, maxNanos: 0)
            }
            state.overflow = 0
        }
    }
}
#endif
