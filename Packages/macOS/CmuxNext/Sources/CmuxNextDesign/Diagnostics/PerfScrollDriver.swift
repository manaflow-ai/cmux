public import AppKit
import CmuxNextWakeups

/// `perf.drive.scroll`: a MEASUREMENT DRIVER, not a feature. It scrolls whatever is under a point of the key window
/// at a steady speed for a few seconds, so a probe on a Release NIGHTLY can make a scroll run for `perf.frames` to
/// time, with no console session, CGEvent posting or Accessibility grant (goal chats-flat-at-any-length).
///
/// Each display-link frame it builds one continuous (trackpad-style, pixel) scroll-wheel event of
/// `px_per_s × frame time` and hands it to the window's `sendEvent`: in-process only, it never posts to the system
/// event stream, so nothing outside the app sees it. The run has a began phase, changed phases and an ended phase.
/// Positive `px_per_s` is the wheel's positive direction (toward the top: older rows); negative goes toward the end.
/// Behind the `perf.probes` gate, at most ``maximumSeconds``; `stop`, the gate's off or its TTL ends it.
@MainActor
public final class PerfScrollDriver {
    public nonisolated static let maximumSeconds = 60.0
    public nonisolated static let maximumSpeed = 20_000.0
    private lazy var client = FrameClient(owner: "perf.drive.scroll", isAnimation: false, on: .app) { [weak self] tick in
        self?.frame(tick) ?? false
    }
    private var steps = ScrollDriveSteps(pxPerSecond: 0, seconds: 0)
    private weak var window: NSWindow?
    /// The point the events aim at, in the window's base coordinates (bottom-left origin).
    private var point: NSPoint = .zero
    private var sent = 0
    private var resolved = 0
    /// Events handed to the hit-tested view because the window could not be attached (no `_window` ivar).
    private var hitTestDeliveries = 0
    private var phaseBegan = false
    private var error: String?

    public init() {}

    /// `action`: "start" with `px_per_s`, `seconds` and optionally `x`, `y` (points from the content view's top
    /// left; default its center); "stop"; anything else reads.
    public func handle(_ params: [String: Any]) -> [String: Any] {
        func number(_ key: String) -> Double? { (params[key] as? NSNumber)?.doubleValue }
        switch params["action"] as? String ?? "read" {
        case "start":
            start(pxPerSecond: number("px_per_s") ?? 2_000, seconds: number("seconds") ?? 5, x: number("x"), y: number("y"))
        case "stop":
            finish()
        default:
            break
        }
        return report
    }

    private func start(pxPerSecond: Double, seconds: Double, x: Double?, y: Double?) {
        finish()
        (sent, resolved, hitTestDeliveries, error) = (0, 0, 0, nil)
        guard pxPerSecond.isFinite, abs(pxPerSecond) <= Self.maximumSpeed, seconds > 0, seconds <= Self.maximumSeconds else {
            error = "px_per_s must be within ±\(Int(Self.maximumSpeed)) and seconds within (0, \(Int(Self.maximumSeconds))]"
            return
        }
        guard let target = NSApp.keyWindow ?? NSApp.mainWindow, let content = target.contentView else {
            error = "no key or main window"
            return
        }
        let bounds = content.bounds
        let local = NSPoint(x: x ?? bounds.midX, y: content.isFlipped ? (y ?? bounds.midY) : bounds.maxY - (y ?? bounds.midY))
        window = target
        point = content.convert(local, to: nil)
        steps = ScrollDriveSteps(pxPerSecond: pxPerSecond, seconds: seconds)
        phaseBegan = false
        client.activate()
    }

    private func frame(_ tick: FrameTick) -> Bool {
        guard let window else { finish(); return false }
        let delta = steps.advance(by: tick.elapsed)
        send(delta: delta, phase: phaseBegan ? 2 : 1, to: window) // kCGScrollPhaseBegan 1, Changed 2
        phaseBegan = true
        if steps.isDone { finish(); return false }
        return true
    }

    /// Ends the run with an ended phase (kCGScrollPhaseEnded 4) if one began.
    private func finish() {
        if phaseBegan, let window { send(delta: 0, phase: 4, to: window) }
        phaseBegan = false
        window = nil
        client.deactivate()
    }

    private func send(delta: Int32, phase: Int64, to window: NSWindow) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else {
            error = "CGEvent(scrollWheelEvent2Source:) returned nil"
            return
        }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        // The global location (top-left origin of the primary screen) and the window, so NSEvent places it in `window`.
        let screen = window.convertPoint(toScreen: point)
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        event.location = CGPoint(x: screen.x, y: primaryHeight - screen.y)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        guard let scroll = NSEvent(cgEvent: event) else { error = "NSEvent(cgEvent:) returned nil"; return }
        // `NSEvent(cgEvent:)` leaves `window` nil for an event that never went through the window server, whatever
        // the window fields say, so `locationInWindow` stays in screen coordinates and `sendEvent`'s hit test misses
        // the chat (fleet run 8b32ae9ce908: ~900 events per leg, 0 in the window). Attach the window the way
        // Chromium's test event utils do (AttachWindowToCGEvent): NSEvent has no window setter, so KVC's setter
        // search (CheckedKVC) finds none and Chromium writes the `_window` ivar; so does this (fleet run
        // fcecbd9398e8: 0 events attached through the `window` key).
        if scroll.window == nil { Self.attach(window, to: scroll) }
        if scroll.window === window {
            resolved += 1
            window.sendEvent(scroll)
        } else if let content = window.contentView,
                  let view = content.hitTest(content.superview?.convert(point, from: nil) ?? point) {
            // No `_window` ivar on this macOS: hand the event to the view under the point, as `sendEvent` would.
            resolved += 1
            hitTestDeliveries += 1
            view.scrollWheel(with: scroll)
        } else {
            error = "the scroll event did not resolve to the target window"
        }
        sent += 1
    }

    /// Sets `event`'s `_window` ivar (an object ivar) to `window`; nothing when this macOS's NSEvent has no such ivar.
    private static func attach(_ window: NSWindow, to event: NSEvent) {
        guard let ivar = class_getInstanceVariable(NSEvent.self, "_window"),
              let encoding = ivar_getTypeEncoding(ivar), encoding.pointee == CChar(UInt8(ascii: "@")) else { return }
        object_setIvar(event, ivar, window)
    }

    private var report: [String: Any] {
        var report: [String: Any] = [
            "driver": "measurement", "running": client.isActive, "events": sent,
            // Events NSEvent placed in the target window (hit-tested at the point); fewer than `events` means the
            // window's own hit test saw another location: the run is not trustworthy.
            "events_in_window": resolved,
            "events_via_hit_test": hitTestDeliveries,
            "px_sent": steps.sent, "px_per_s": steps.pxPerSecond, "seconds": steps.seconds,
        ]
        if let error { report["error"] = error }
        return report
    }
}

/// The driver's pacing: whole pixels per frame from a speed and frame times, with the fraction carried, so the
/// run's total is the speed times its time (unit-tested without a display).
public nonisolated struct ScrollDriveSteps: Sendable, Equatable {
    let pxPerSecond: Double
    let seconds: Double
    private(set) var elapsed: Double = 0
    private(set) var sent: Int = 0
    private var exact: Double = 0

    init(pxPerSecond: Double, seconds: Double) {
        self.pxPerSecond = pxPerSecond
        self.seconds = seconds
    }

    var isDone: Bool { elapsed >= seconds - 1e-9 }

    /// The pixels for one frame of `dt` seconds (the last frame stops at `seconds`).
    mutating func advance(by dt: Double) -> Int32 {
        let step = max(0, min(dt, seconds - elapsed))
        elapsed += step
        exact += pxPerSecond * step
        let whole = Int(exact.rounded(.towardZero))
        let delta = whole - sent
        sent = whole
        return Int32(clamping: delta)
    }
}
