public import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// `perf.drive.jump`: a MEASUREMENT DRIVER, not a feature. It jumps the open chat to its latest message again and
/// again, so a probe on a Release NIGHTLY can time jump-to-bottom with nothing touching the Mac (goal
/// jump-to-bottom-instant: p95 <= 100 ms, the 100k and 1M readings <= 1.2x the 1k one; Leo 2026-11-29: "ya ok i'd like
/// us to aim for smooth 120hz tbh"). Release drops `debug.key`, so before this no fleet Mac could press End in a NIGHTLY
/// and the bound stayed unreadable.
///
/// Each jump: a short trackpad-style scroll toward older rows (`away_px` over ``awaySeconds``, as `perf.drive.scroll`
/// builds it, sent to the chat page window's `sendEvent`), a rest of ``restSeconds``, then End: a key-down and key-up
/// `NSEvent` posted to this app's own event queue (`NSApp.postEvent`) for the key window, stamped with the time it was
/// posted, so it takes the path a real key takes (`CmuxApplication.sendEvent`, the key router, Chromium). The page's
/// transcript reads End outside a field as Jump to latest (VirtualTranscript `endKey` / `rowKeyDown`), and the page
/// times it: keydown `timeStamp` (this event's time) to the first painted frame the latest message shows (perf.ts
/// `timeJump`). That timing is `agent.chat.perf`'s `jump.to_visible`: run a capture over the drive and read it. Posted
/// input is marked synthetic (`SyntheticInput`), so it never counts as the person's gesture.
///
/// End typed into the composer is the composer's (a caret move), so the page must have the keyboard outside a field.
/// `blur: true` first posts Escape, which takes the keyboard out of an idle composer (Composer.tsx); Escape in a chat
/// with a turn running stops that turn, so the probe only blurs fixture chats with nothing running. It sends nothing
/// else: no Return, letters or modifiers. It runs only while the key window is a child window (the chat's Chromium page
/// window); with the shell window key End could reach another view, so it refuses and says why. Behind the
/// `perf.probes` gate; `stop`, the gate's off or its TTL ends it.
@MainActor
public final class PerfJumpDriver {
    public nonisolated static let maximumJumps = 200
    public nonisolated static let intervalRange = 0.6...10.0
    public nonisolated static let awayRange = 200.0...20_000.0
    /// Frames `focus: true` waits for the composer's page window to become key.
    static let focusFrames = 90
    /// Gives the focused pane's chat composer the keyboard; false when no chat is shown there.
    private let focusComposer: @MainActor () -> Bool
    private var focusing = 0
    private var blur = false
    private lazy var client = FrameClient(owner: "perf.drive.jump", isAnimation: false, on: .app) { [weak self] tick in
        self?.frame(tick) ?? false
    }
    private var plan = JumpDrivePlan(count: 0, interval: 1, awayPx: 0)
    private weak var window: NSWindow?
    private var ends = 0
    private var scrolls = 0
    private var scrollsInWindow = 0
    private var target: [String: Any] = [:]
    private var error: String?

    public init(focusComposer: @escaping @MainActor () -> Bool = { false }) {
        self.focusComposer = focusComposer
    }

    /// `action`: "start" with `count` (jumps, 1 to ``maximumJumps``, default 20), `interval_ms` (600 to 10000, default
    /// 1500), `away_px` (200 to 20000, default 4000), `focus` and `blur`; "stop"; anything else reads.
    public func handle(_ params: [String: Any]) -> [String: Any] {
        func number(_ key: String) -> Double? { (params[key] as? NSNumber)?.doubleValue }
        switch params["action"] as? String ?? "read" {
        case "start":
            start(count: number("count") ?? 20, interval: (number("interval_ms") ?? 1_500) / 1_000,
                  awayPx: number("away_px") ?? 4_000, focus: params["focus"] as? Bool == true,
                  blur: params["blur"] as? Bool == true)
        case "stop":
            finish()
        default:
            break
        }
        return report
    }

    private func start(count: Double, interval: Double, awayPx: Double, focus: Bool, blur: Bool) {
        finish()
        (ends, scrolls, scrollsInWindow, target, error) = (0, 0, 0, [:], nil)
        guard count.isFinite, count >= 1, count <= Double(Self.maximumJumps), Self.intervalRange.contains(interval),
              Self.awayRange.contains(awayPx) else {
            error = "count must be 1 to \(Self.maximumJumps), interval_ms 600 to 10000 and away_px 200 to 20000"
            return
        }
        plan = JumpDrivePlan(count: Int(count), interval: interval, awayPx: awayPx)
        self.blur = blur
        if focus, NSApp.keyWindow?.parent == nil {
            guard focusComposer() else {
                error = "focus: no chat is shown in the focused pane"
                return
            }
            focusing = Self.focusFrames
            client.activate()
            return
        }
        begin()
    }

    private func begin() {
        guard let key = NSApp.keyWindow else {
            error = "no key window"
            return
        }
        target = [
            "window": String(describing: type(of: key)),
            "child": key.parent != nil,
            "first_responder": key.firstResponder.map { String(describing: type(of: $0)) } ?? "none",
        ]
        guard key.parent != nil else {
            error = "the key window is not a chat page (no chat has the keyboard): \(target["window"] ?? "?")"
            return
        }
        window = key
        if blur { postKey(.escape, to: key) }
        client.activate()
    }

    private func frame(_ tick: FrameTick) -> Bool {
        if focusing > 0 {
            focusing -= 1
            guard NSApp.keyWindow?.parent != nil || focusing == 0 else { return true }
            focusing = 0
            begin()
            if window == nil { client.deactivate(); return false }
            return true
        }
        guard let window, window.isKeyWindow else {
            if !plan.isDone { error = "the chat page stopped being the key window after \(ends) jumps" }
            finish()
            return false
        }
        for step in plan.advance(by: tick.elapsed) {
            switch step {
            case .scroll(let delta, let phase): scroll(delta: delta, phase: phase, in: window)
            case .end: postKey(.end, to: window)
            }
        }
        if plan.isDone { finish(); return false }
        return true
    }

    private enum Key { case end, escape }

    private func postKey(_ key: Key, to window: NSWindow) {
        let (characters, code): (String, UInt16) = switch key {
        case .end: ("\u{F72B}", 119) // NSEndFunctionKey
        case .escape: ("\u{1b}", 53)
        }
        let flags: NSEvent.ModifierFlags = key == .end ? [.function] : []
        let now = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: now, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                             keyCode: code)
        }
        guard let down = event(.keyDown), let up = event(.keyUp) else {
            error = "NSEvent.keyEvent returned nil"
            return
        }
        SyntheticInput.register([down, up])
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        if key == .end { ends += 1 }
    }

    /// One continuous pixel scroll event at the window's content center, as `PerfScrollDriver` sends it.
    private func scroll(delta: Int32, phase: Int64, in window: NSWindow) {
        guard let content = window.contentView,
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else {
            error = "no content view or CGEvent(scrollWheelEvent2Source:) returned nil"
            return
        }
        scrolls += 1
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        let point = content.convert(NSPoint(x: content.bounds.midX, y: content.bounds.midY), to: nil)
        let screen = window.convertPoint(toScreen: point)
        event.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        guard let wheel = NSEvent(cgEvent: event) else { error = "NSEvent(cgEvent:) returned nil"; return }
        // As PerfScrollDriver: an event that never went through the window server has no window until one is attached.
        if wheel.window == nil { CheckedKVC.set("window", to: window, on: wheel) }
        guard wheel.window === window else {
            error = "the scroll event did not resolve to the target window"
            return
        }
        scrollsInWindow += 1
        window.sendEvent(wheel)
    }

    private func finish() {
        window = nil
        focusing = 0
        client.deactivate()
    }

    private var report: [String: Any] {
        var report: [String: Any] = [
            "driver": "measurement", "running": client.isActive, "focusing": focusing > 0, "ends": ends,
            // Scroll events placed in the page window; fewer than `scroll_events` means the view may not have left the end.
            "scroll_events": scrolls, "scroll_events_in_window": scrollsInWindow,
            "count": plan.count, "interval_ms": plan.interval * 1_000, "away_px": plan.awayPx, "target": target,
        ]
        if let error { report["error"] = error }
        return report
    }
}

/// The driver's schedule (unit-tested without a display): jump `n` starts at `n × interval` from the first frame with a
/// scroll of `awayPx` toward older rows over ``awaySeconds`` (began, changed, then an ended phase), rests until
/// `awaySeconds + restSeconds`, then presses End.
public nonisolated struct JumpDrivePlan: Sendable, Equatable {
    enum Step: Sendable, Equatable {
        /// Pixels toward older rows and a CGScrollPhase (1 began, 2 changed, 4 ended).
        case scroll(Int32, Int64)
        case end
    }

    static let awaySeconds = 0.25
    static let restSeconds = 0.3
    let count: Int
    let interval: Double
    let awayPx: Double
    private(set) var elapsed: Double = 0
    private(set) var jump = 0
    /// This jump's scroll: pixels sent so far, whether its began phase went out, whether its ended phase did.
    private var sent = 0
    private var began = false
    private var ended = false

    init(count: Int, interval: Double, awayPx: Double) {
        self.count = max(0, count)
        self.interval = max(interval, Self.awaySeconds + Self.restSeconds)
        self.awayPx = awayPx
    }

    var isDone: Bool { jump >= count }

    /// The steps due on a frame `dt` seconds after the previous one (the first frame passes 0). The scroll's pixels
    /// follow its time, whole pixels with the fraction carried, so each jump scrolls `awayPx` however frames fall.
    mutating func advance(by dt: Double) -> [Step] {
        elapsed += max(0, dt)
        var due: [Step] = []
        while !isDone {
            let local = elapsed - Double(jump) * interval
            if local < -1e-9 { break }
            if !ended {
                let want = Int((awayPx * min(local, Self.awaySeconds) / Self.awaySeconds).rounded(.towardZero))
                due.append(.scroll(Int32(clamping: want - sent), began ? 2 : 1))
                (sent, began) = (want, true)
                if local < Self.awaySeconds - 1e-9 { break }
                due.append(.scroll(0, 4))
                ended = true
            }
            if local + 1e-9 < Self.awaySeconds + Self.restSeconds { break }
            due.append(.end)
            (jump, sent, began, ended) = (jump + 1, 0, false, false)
        }
        return due
    }
}
