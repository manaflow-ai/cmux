import CmuxNextCompat
import CoreFoundation
import CmuxNextWakeups
#if DEBUG || CMUX_BENCH_HOOKS
import Darwin
#endif

/// Decides, on the thread that calls it, whether a CEF `OnScheduleMessagePumpWork` request from a
/// Chromium thread must wake the main thread (``CEFMessagePump``).
///
/// Every off-main request posted a block to the main run loop and woke it, even a delayed request
/// whose deadline came after the pump's armed fire: the main thread woke only to keep the earlier
/// deadline. Such a request is now kept here with no wake, and the main thread merges it into its
/// schedule the next time it touches the pump (``take()``: before every pass and every re-arm),
/// so it is never lost, whatever CEF reports after the pass, and a stale block that moves the
/// armed fire later (a request posted before the drop but run after it) cannot strand it.
///
/// - An immediate request (0 ms) always goes through.
/// - With no armed deadline published (none armed, an immediate pass pending, a pass running, a
///   re-arm in progress, or an old fork whose pump has a safety net), it goes through.
/// - With an armed deadline already due, it goes through (the timer may be firing now).
/// - A delayed request is kept, with no wake, only while the armed deadline is in the future and
///   not later than the request's own.
///
/// The decision and the main thread's ``take()`` hold one lock, so a request is either merged by
/// the next take or decided against the deadline that take publishes; none falls between them.
/// A request that goes through is one main wake, recorded in the wakeup ledger (owner
/// `CEFMessagePump`, reason `cross-thread request`, in DEBUG and bench builds followed by the
/// requesting thread's name and immediate or delayed); a kept one is a counter (``kept``).
nonisolated final class CEFPumpCrossThreadGate: Sendable {
    private struct State {
        /// The armed fire's deadline, `CLOCK_UPTIME_RAW` nanoseconds; nil when none may be trusted.
        var armed: UInt64?
        /// The earliest deadline of the requests kept since the last ``take()``.
        var earliestKept: UInt64?
        /// Retained opaque address of the main run loop's `CFRunLoopSource0` for immediate work
        /// (0 when detached). Stored as `UInt` because `CFRunLoopSourceSignal` is thread-safe
        /// across threads while `CFRunLoopSource` is not marked `Sendable` in CoreFoundation.
        var immediateSourceAddress: UInt = 0
        /// Immediate (`delay <= 0`) cross-thread requests signaled via `immediateSource` and not yet absorbed.
        var pendingImmediate: Int = 0
    }

    // Lock carve-out (CLAUDE.md): a synchronous compare-and-record called from Chromium threads
    // inside a C callback; an actor would add a hop and a wake, the thing this type removes.
    private let state = Mutex(State())
    private let keptRequests = Atomic<UInt64>(0)
    /// Lever 4e (``CEFMessagePump/runAtSteps()``): whether immediate requests on their way to the main thread are
    /// counted, and how many are posted and not delivered yet (``CEFMessagePump/runIfDueAtStep()`` counts them as
    /// work CEF asked for). Off, nothing is counted.
    private let countsImmediate = Atomic<Bool>(false)
    private let immediateInFlight = Atomic<Int>(0)
    private let ledger: WakeupLedger

    /// - Parameter ledger: Where requests that wake the main thread are counted.
    init(ledger: WakeupLedger = .shared) {
        self.ledger = ledger
    }

    deinit {
        let oldAddress = state.withLock { state -> UInt in
            let address = state.immediateSourceAddress
            state.immediateSourceAddress = 0
            return address
        }
        if let pointer = UnsafeRawPointer(bitPattern: oldAddress) {
            Unmanaged<CFRunLoopSource>.fromOpaque(pointer).release()
        }
    }

    /// Main thread, before it changes the pump's schedule: stops keeping requests (none is
    /// published until ``publish(deadlineNanos:)``) and returns the earliest deadline of those
    /// kept since the last take, which the caller merges into its schedule.
    func take() -> UInt64? {
        state.withLock { state in
            state.armed = nil
            defer { state.earliestKept = nil }
            return state.earliestKept
        }
    }

    /// Main thread, after it armed the pump's timer: the armed fire's deadline (uptime
    /// nanoseconds), or nil to keep no request (nothing armed, an immediate pass, an old fork).
    func publish(deadlineNanos: UInt64?) {
        state.withLock { $0.armed = deadlineNanos }
    }

    /// Any thread: whether a request for work `delayMilliseconds` from `nowNanos` must wake the
    /// main thread. A request that does not is kept for the next ``take()``.
    func admit(delayMilliseconds: Int64, nowNanos: UInt64) -> Bool {
        if delayMilliseconds > 0 {
            let requested = nowNanos &+ UInt64(delayMilliseconds) &* 1_000_000
            let kept = state.withLock { state -> Bool in
                guard let armed = state.armed, armed > nowNanos, armed <= requested else { return false }
                state.earliestKept = min(state.earliestKept ?? .max, requested)
                return true
            }
            if kept {
                keptRequests.add(1, ordering: .relaxed)
                return false
            }
        }
        #if DEBUG || CMUX_BENCH_HOOKS
        // Which Chromium thread asks, and for now or later (bench builds): names the cause of a wake (HOT PATH AUDIT
        // browser: the pump woke main 8 -> 104 times/s as busy hidden terminals went 0 -> 24, STATUS 9946).
        ledger.record("CEFMessagePump", reason: "cross-thread request (\(Self.threadName()), \(delayMilliseconds > 0 ? "delayed" : "immediate"))")
        #else
        ledger.record("CEFMessagePump", reason: "cross-thread request")
        #endif
        return true
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The calling thread's name (Chromium names its threads: `ThreadPoolBackgroundWorker`, `Chrome_IOThread`...).
    private static func threadName() -> String {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 64) { buffer in  // 64: MAXTHREADNAMESIZE, on the stack
            guard let base = buffer.baseAddress, pthread_getname_np(pthread_self(), base, buffer.count) == 0, base[0] != 0 else { return "unnamed" }
            return String(cString: base)
        }
    }
    #endif

    /// Delayed cross-thread requests kept with no main wake because an earlier fire was armed.
    var kept: UInt64 { keptRequests.load(ordering: .relaxed) }

    /// Main thread, once: immediate requests on their way are counted from now on (lever 4e).
    func countImmediateRequests() { countsImmediate.store(true, ordering: .relaxed) }

    /// Any thread, for an immediate request it posts to the main run loop: true when counted (the caller then calls
    /// ``immediateDelivered()`` once its block delivered it to the pump).
    func immediatePosted() -> Bool {
        guard countsImmediate.load(ordering: .relaxed) else { return false }
        immediateInFlight.add(1, ordering: .relaxed)
        return true
    }

    /// Main thread: a counted immediate request reached the pump.
    func immediateDelivered() { immediateInFlight.subtract(1, ordering: .relaxed) }

    /// Main thread: attaches or detaches the pump's `CFRunLoopSource0` so Chromium threads can
    /// signal immediate work directly without allocating a `CFRunLoopPerformBlock` closure or
    /// arming a `CFRunLoopTimer`.
    func attachImmediateSource(_ source: CFRunLoopSource?) {
        let newAddress = source.map { UInt(bitPattern: Unmanaged.passRetained($0).toOpaque()) } ?? 0
        let oldAddress: UInt = state.withLock { state in
            let previous = state.immediateSourceAddress
            state.immediateSourceAddress = newAddress
            if newAddress == 0 {
                let dropped = state.pendingImmediate
                state.pendingImmediate = 0
                if dropped > 0 { pendingImmediateCount.subtract(dropped, ordering: .relaxed) }
            }
            return previous
        }
        if let pointer = UnsafeRawPointer(bitPattern: oldAddress) {
            Unmanaged<CFRunLoopSource>.fromOpaque(pointer).release()
        }
    }

    /// Any thread: signals the main run loop's `CFRunLoopSource0` for an immediate (`delay <= 0`)
    /// request. Returns false when no source is attached (stopped pump or unit test double).
    func signalImmediate() -> Bool {
        let signaled: Bool = state.withLock { state in
            guard let pointer = UnsafeRawPointer(bitPattern: state.immediateSourceAddress) else { return false }
            let source = Unmanaged<CFRunLoopSource>.fromOpaque(pointer).takeUnretainedValue()
            state.armed = nil
            state.pendingImmediate &+= 1
            CFRunLoopSourceSignal(source)
            return true
        }
        guard signaled else { return false }
        pendingImmediateCount.add(1, ordering: .relaxed)
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return true
    }

    /// Main thread: absorbs all immediate cross-thread requests signaled since the last take.
    func takeImmediate() -> Int {
        let count = state.withLock { state -> Int in
            let pending = state.pendingImmediate
            state.pendingImmediate = 0
            return pending
        }
        if count > 0 { pendingImmediateCount.subtract(count, ordering: .relaxed) }
        return count
    }

    /// Lock-free mirror of `state.pendingImmediate` for ``immediatePending``.
    private let pendingImmediateCount = Atomic<Int>(0)

    /// Whether an immediate request is on its way to the main thread's pump: CEF asked for work now.
    var immediatePending: Bool {
        immediateInFlight.load(ordering: .relaxed) > 0 || pendingImmediateCount.load(ordering: .relaxed) > 0
    }
}
