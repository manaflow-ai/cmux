import CoreFoundation
import Foundation

/// The scheduler primitive that drives the external message pump. Immediate work (`delay <= 0`)
/// signals a `CFRunLoopSource0` (running in `__CFRunLoopDoSources0` before the turn's Core
/// Animation commit, matching Chromium's `MessagePumpCFRunLoopBase`), while future delayed work
/// (`delay > 0`) arms one reusable `CFRunLoopTimer`.
protocol CEFPumpTimer: AnyObject {
    /// Called on the main thread when a delayed timer fires (or any fire on test doubles).
    var onFire: (() -> Void)? { get set }
    /// Fires once, `delay` seconds from now (0 = immediate on the current run loop pass).
    /// `tolerance` lets the system coalesce delayed wakeups with others.
    func arm(after delay: TimeInterval, tolerance: TimeInterval)
    /// Cancels the pending delayed fire, if any.
    func disarm()
    /// Removes the timer and source from the run loop for good.
    func invalidate()
}

/// Drives `CEFMessagePump` on the main run loop in common modes (so it keeps running during menu
/// tracking, live resize, scroll tracking and modal panels):
///
/// - **Immediate work (`delay <= 0`)**: signals a version-0 `CFRunLoopSource` (`CFRunLoopSource0`)
///   added to `CFRunLoopGetMain()` in `.commonModes`. Signalling a `CFRunLoopSource0` costs no
///   kernel timer arming (`mk_timer_arm`), allocates nothing, is thread-safe from Chromium threads
///   (``immediateSource``), and runs in `__CFRunLoopDoSources0` **before** `BeforeWaiting` (Core
///   Animation commit) in the same run loop turn — eliminating the extra turn + timer trap that
///   delayed Chromium input acks and compositor frames during 120 Hz scrolling.
/// - **Delayed work (`delay > 0`)**: arms one reusable `CFRunLoopTimer` that stays parked in the
///   run loop between arms (`isTimerArmed` skips redundant `CFRunLoopTimerSetNextFireDate` calls).
final class CEFRunLoopPumpTimer: CEFPumpTimer {
    /// Weak bridge retained by `CFRunLoopSourceContext` so invalidation never leaves a dangling pointer.
    private final class SourceTarget {
        weak var owner: CEFRunLoopPumpTimer?
        init(_ owner: CEFRunLoopPumpTimer) { self.owner = owner }
    }

    var onFire: (() -> Void)?
    /// Called on the main thread when the immediate `CFRunLoopSource0` fires. Falls back to
    /// ``onFire`` when unset.
    var onImmediateFire: (() -> Void)?

    private var timer: CFRunLoopTimer?
    private var source: CFRunLoopSource?
    /// Tracks whether `timer` has a real future fire date (as opposed to parked at `+parkedInterval`),
    /// so `disarm()` avoids kernel `CFRunLoopTimerSetNextFireDate` syscalls when already parked.
    private var isTimerArmed = false

    /// Longer than any real wait: the timer repeats at this interval only so
    /// that it stays valid after a fire; every real fire date is set by `arm`.
    private static let parkedInterval: CFTimeInterval = 1.0e10

    /// The `CFRunLoopSource0` for immediate work, safe to signal from any Chromium thread via
    /// `CFRunLoopSourceSignal` + `CFRunLoopWakeUp(CFRunLoopGetMain())`.
    var immediateSource: CFRunLoopSource? { source }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Diagnostic counters for tests verifying zero timer syscalls on immediate work.
    private(set) var timerArmCalls = 0
    private(set) var timerDisarmCalls = 0
    private(set) var sourceSignalCalls = 0
    #endif

    init() {
        // wakeup-allow: CEF external pump, one-shot at the delayed deadline CEF requests (parked between arms)
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + Self.parkedInterval, Self.parkedInterval, 0, 0
        ) { [weak self] _ in
            MainActor.assumeIsolated { // main-proof: the timer is added only to CFRunLoopGetMain() (below)
                guard let self else { return }
                // After firing, the repeating timer automatically advances by `parkedInterval`,
                // so it is already parked with no disarm syscall needed.
                self.isTimerArmed = false
                self.onFire?()
            }
        }
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, .commonModes)
        self.timer = timer

        let target = SourceTarget(self)
        var context = CFRunLoopSourceContext(
            version: 0,
            info: Unmanaged.passUnretained(target).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<SourceTarget>.fromOpaque(info).retain()
                return UnsafeRawPointer(info)
            },
            release: { info in
                guard let info else { return }
                Unmanaged<SourceTarget>.fromOpaque(info).release()
            },
            copyDescription: nil,
            equal: nil,
            hash: nil,
            schedule: nil,
            cancel: nil,
            perform: { info in
                guard let info else { return }
                let target = Unmanaged<SourceTarget>.fromOpaque(info).takeUnretainedValue()
                // main-proof: the source is added only to CFRunLoopGetMain() (below)
                MainActor.assumeIsolated { target.owner?.handleImmediateSourceFire() }
            }
        )
        if let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            self.source = source
        }
    }

    func arm(after delay: TimeInterval, tolerance: TimeInterval) {
        if delay <= 0 {
            if isTimerArmed { disarm() }
            if let source {
                #if DEBUG || CMUX_BENCH_HOOKS
                sourceSignalCalls += 1
                #endif
                CFRunLoopSourceSignal(source)
                CFRunLoopWakeUp(CFRunLoopGetMain())
                return
            }
        }
        guard let timer else { return }
        isTimerArmed = true
        #if DEBUG || CMUX_BENCH_HOOKS
        timerArmCalls += 1
        #endif
        CFRunLoopTimerSetTolerance(timer, tolerance)
        // wakeup-allow: CEF external pump, one-shot at the delay CEF requests
        CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + max(0, delay))
    }

    func disarm() {
        guard isTimerArmed, let timer else { return }
        isTimerArmed = false
        #if DEBUG || CMUX_BENCH_HOOKS
        timerDisarmCalls += 1
        #endif
        CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + Self.parkedInterval)
    }

    func invalidate() {
        if let source { CFRunLoopSourceInvalidate(source) }
        source = nil
        if let timer { CFRunLoopTimerInvalidate(timer) }
        timer = nil
        isTimerArmed = false
        onFire = nil
        onImmediateFire = nil
    }

    private func handleImmediateSourceFire() {
        if let onImmediateFire {
            onImmediateFire()
        } else {
            onFire?()
        }
    }
}
