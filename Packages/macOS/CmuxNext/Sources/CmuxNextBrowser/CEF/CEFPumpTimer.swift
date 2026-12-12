import CoreFoundation
import Foundation

/// The one timer that drives the external message pump. The pump re-arms it
/// for each CEF request instead of creating timers, so a new request always
/// replaces the previous fire date.
protocol CEFPumpTimer: AnyObject {
    /// Called on the main thread when the timer fires.
    var onFire: (() -> Void)? { get set }
    /// Fires once, `delay` seconds from now (0 = on the next run loop pass).
    /// `tolerance` lets the system coalesce the wakeup with others.
    func arm(after delay: TimeInterval, tolerance: TimeInterval)
    /// Cancels the pending fire, if any.
    func disarm()
    /// Removes the timer from the run loop for good.
    func invalidate()
}

/// A `CFRunLoopTimer` on the main run loop in common modes, so it also fires
/// during menu tracking, live resize and modal panels. It stays in the run
/// loop while disarmed (fire date in the distant future), so arming costs no
/// allocation. Owned and cancellable; there is no `asyncAfter`.
///
/// A fire date change is not free: `CFRunLoopTimerSetNextFireDate` looks the
/// timer up in each of the main run loop's common modes. Sentry
/// CMUXTERM-MACOS-4QGH and -4CJX (NEXT nightly 2026-12-04) sampled 0.7 s and
/// 2.6 s main-thread stalls in that lookup from `disarm()`, which every CEF
/// request with no wake made on a timer that was already parked. A parked timer now stays
/// as it is: `disarm()` writes nothing until an `arm` or a fire moved it.
final class CEFRunLoopPumpTimer: CEFPumpTimer {
    var onFire: (() -> Void)?
    private var timer: CFRunLoopTimer?
    /// True while the fire date is the parked one: after `init`, `disarm()` and each fire (the
    /// repeat interval re-parks it), false after an `arm`.
    private(set) var isParked = true
    /// The tolerance last set, so an `arm` with the same one sets none.
    private var tolerance: TimeInterval = 0
    /// Fire date writes so far (tests).
    private(set) var fireDateWrites = 0
    /// Longer than any real wait: the timer repeats at this interval only so
    /// that it stays valid after a fire; every real fire date is set by `arm`.
    private static let parkedInterval: CFTimeInterval = 1.0e10

    init() {
        // wakeup-allow: CEF external pump, one-shot at the delay CEF requests (parked between arms)
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + Self.parkedInterval, Self.parkedInterval, 0, 0
        ) { [weak self] _ in
            MainActor.assumeIsolated { // main-proof: the timer is added only to CFRunLoopGetMain() (below)
                self?.isParked = true // a fire moves the next fire date one parked interval out
                self?.onFire?()
            }
        }
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, .commonModes)
        self.timer = timer
    }

    func arm(after delay: TimeInterval, tolerance: TimeInterval) {
        guard let timer else { return }
        if tolerance != self.tolerance {
            CFRunLoopTimerSetTolerance(timer, tolerance)
            self.tolerance = tolerance
        }
        // wakeup-allow: CEF external pump, one-shot at the delay CEF requests
        CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + max(0, delay))
        isParked = false
        fireDateWrites += 1
    }

    func disarm() {
        guard let timer, !isParked else { return }
        CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + Self.parkedInterval)
        isParked = true
        fireDateWrites += 1
    }

    func invalidate() {
        if let timer { CFRunLoopTimerInvalidate(timer) }
        timer = nil
        onFire = nil
    }
}
