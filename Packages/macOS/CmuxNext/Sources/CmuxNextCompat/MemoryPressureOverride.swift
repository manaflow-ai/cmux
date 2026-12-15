extension KernelMemoryPressureSource {
    /// The app's memory pressure source (its composition root passes it to ``MemoryPressureEvents``): the kernel's.
    /// A build with the debug control surface (DEBUG, or the bench configuration's `CMUX_BENCH_HOOKS`) wraps it in a
    /// ``MemoryPressureOverride``, so `debug.hibernation.pressure` sets the level every holder reads; any other build
    /// reads the kernel, unwrapped.
    public static func app() -> any MemoryPressureSource {
        #if DEBUG || CMUX_BENCH_HOOKS
        MemoryPressureOverride(KernelMemoryPressureSource())
        #else
        KernelMemoryPressureSource()
        #endif
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
/// A memory pressure source a debug build can set (`debug.hibernation.pressure`): the kernel's (`inner`) until a level
/// is injected. While one is, every read returns it and the kernel's own events are dropped, so the level the app's
/// ``MemoryPressureEvents`` hand out and read again is the injected one, for every holder at once (the spare pools, the
/// next Cmd-N's reservation, the warm-ups, hibernation, the memory report). Clearing it returns to the kernel's readings.
///
/// ```swift
/// override.inject(.warning, event: true) // reads say warning, and the kernel's event for it is delivered now
/// override.inject(nil, event: false)     // reads are the kernel's again; holders find it at their next read
/// ```
public final class MemoryPressureOverride: MemoryPressureSource {
    private struct State {
        var injected: MemoryPressureLevel?
        var deliver: (@MainActor @Sendable (MemoryPressureLevel) -> Void)?
        var reads = 0
    }

    private let inner: any MemoryPressureSource
    // Lock carve-out: start and cancel run from MemoryPressureEvents' init and deinit on any thread; reads and
    // injections run on the main actor. O(1) sections; the delivery runs outside the lock.
    private let state = Mutex(State())

    /// Wraps `inner`, the kernel's source in the app.
    public init(_ inner: any MemoryPressureSource) {
        self.inner = inner
    }

    /// The injected level; nil when reads are the kernel's.
    public var injected: MemoryPressureLevel? { state.withLock { $0.injected } }

    /// How many times the app read the level (``currentLevel()``, one `sysctl` each when nothing is injected).
    public var reads: Int { state.withLock { $0.reads } }

    public func start(delivering deliver: @escaping @MainActor @Sendable (MemoryPressureLevel) -> Void) {
        state.withLock { $0.deliver = deliver }
        inner.start { [weak self] level in
            guard self?.injected == nil else { return } // an injected level holds until it is cleared
            deliver(level)
        }
    }

    public func cancel() {
        state.withLock { $0.deliver = nil }
        inner.cancel()
    }

    public func currentLevel() -> MemoryPressureLevel? {
        let injected = state.withLock { state in
            state.reads += 1
            return state.injected
        }
        return injected ?? inner.currentLevel()
    }

    /// Sets the level every read returns (nil: the kernel's again). With `event`, an injected level is also delivered
    /// now, as the kernel's event for it would be; without, holders find it at their next read.
    ///
    /// - Parameters:
    ///   - level: The level to inject, or nil to clear the injection.
    ///   - event: Whether to deliver an injected level now.
    @MainActor public func inject(_ level: MemoryPressureLevel?, event: Bool) {
        let deliver = state.withLock { state in
            state.injected = level
            return state.deliver
        }
        if event, let level { deliver?(level) }
    }
}

extension MemoryPressureEvents {
    /// The debug override the app reads through (``KernelMemoryPressureSource/app()``); nil for any other source.
    public var debugOverride: MemoryPressureOverride? { source as? MemoryPressureOverride }
}
#endif
