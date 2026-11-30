public import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// `perf.drive.keys`: a MEASUREMENT DRIVER, not a feature. It types into the focused chat composer at a steady pace so a
/// probe on a Release NIGHTLY can time key-to-glyph with nothing typing on the Mac (goal key-to-glyph-at-1m-under-duress,
/// p99 <= 50 ms at 1M rows; Leo 2026-11-29: "ya ok i'd like us to aim for smooth 120hz tbh"). Release drops `debug.key`,
/// so before this a fleet Mac had no way to type into a NIGHTLY and the bound stayed unreadable.
///
/// What it types: `count` lowercase letters, one every `interval_ms`, then as many Deletes, so the composer ends as it
/// began. Never Return, a modifier or any other key: it cannot send a message or run a shortcut. Each key is a key-down
/// and key-up `NSEvent` posted to this app's own event queue (`NSApp.postEvent`) for the key window, stamped with the
/// time it was posted: in-process only, nothing outside the app sees it, and it takes the path a real key takes from the
/// queue (`CmuxApplication.sendEvent`, the key router, the responder chain). The app marks it synthetic as any posted
/// input (`SyntheticInput`), so it never counts as the person's gesture.
///
/// It runs only while the key window is a child window (the chat's Chromium page window, key while its composer has the
/// keyboard, `DebugKeyRoute`); with the shell window key a letter could reach a shortcut, so it refuses and says why.
/// `focus: true` first gives the focused pane's chat composer the keyboard (``focusComposer``, set by the app) and
/// waits up to ``focusFrames`` frames for its page window to become key.
///
/// It times each letter as `perf.input_latency` does (``InputLatencyLog``): post time to the end of the main run-loop
/// turn that handled it (`app_dispatch_*`), and to the display time of the first frame after that turn (`app_frame_*`).
/// The glyph itself is drawn by the page in Chromium a frame or more later: the page's own keydown-to-paint for these
/// keys (the keydown's `timeStamp` is this event's time) is `agent.chat.perf`'s `typing.to_paint`, so run a capture over
/// the drive and read both. Behind the `perf.probes` gate; `stop`, the gate's off or its TTL ends it.
@MainActor
public final class PerfKeyDriver {
    public nonisolated static let maximumKeys = 600
    public nonisolated static let intervalRange = 0.03...2.0
    /// Frames to wait after the last key for its frame before the run ends anyway.
    static let tailFrames = 240
    /// Frames `focus: true` waits for the composer's page window to become key.
    static let focusFrames = 90
    /// Gives the focused pane's chat composer the keyboard; false when no chat is shown there. Set by the app.
    public var focusComposer: @MainActor () -> Bool = { false }
    private var focusing = 0
    private lazy var client = FrameClient(owner: "perf.drive.keys", isAnimation: false, on: .app) { [weak self] tick in
        self?.frame(tick) ?? false
    }
    private var plan = KeyDrivePlan(count: 0, interval: 1)
    private weak var window: NSWindow?
    private var observer: CFRunLoopObserver?
    private var keyMonitor: Any?
    private var log = InputLatencyLog()
    /// Post times of letters not yet seen by the key monitor.
    private var posted: [TimeInterval] = []
    private var letters = 0
    private var deletes = 0
    private var delivered = 0
    private var tail = 0
    private var target: [String: Any] = [:]
    private var error: String?

    public init() {}

    /// `action`: "start" with `count` (letters, 1 to ``maximumKeys``, default 60) and `interval_ms` (30 to 2000,
    /// default 120); "stop"; anything else reads.
    public func handle(_ params: [String: Any]) -> [String: Any] {
        func number(_ key: String) -> Double? { (params[key] as? NSNumber)?.doubleValue }
        switch params["action"] as? String ?? "read" {
        case "start":
            start(count: number("count") ?? 60, interval: (number("interval_ms") ?? 120) / 1_000,
                  focus: params["focus"] as? Bool == true)
        case "stop":
            finish()
        default:
            break
        }
        return report
    }

    private func start(count: Double, interval: Double, focus: Bool) {
        finish()
        (log, posted, letters, deletes, delivered, tail, target, error) = (InputLatencyLog(), [], 0, 0, 0, 0, [:], nil)
        guard count.isFinite, count >= 1, count <= Double(Self.maximumKeys), Self.intervalRange.contains(interval) else {
            error = "count must be 1 to \(Self.maximumKeys) and interval_ms 30 to 2000"
            return
        }
        plan = KeyDrivePlan(count: Int(count), interval: interval)
        if focus, NSApp.keyWindow?.parent == nil {
            guard focusComposer() else {
                error = "focus: no chat is shown in the focused pane"
                return
            }
            // Its page window becomes key a few frames later; `frame` begins the run then.
            focusing = Self.focusFrames
            client.activate()
            return
        }
        begin()
    }

    /// Types into the key window if it is a chat page; otherwise says why not.
    private func begin() {
        guard let key = NSApp.keyWindow else {
            error = "no key window"
            return
        }
        target = Self.describe(key)
        guard key.parent != nil else {
            error = "the key window is not a chat page (no composer has the keyboard): \(target["window"] ?? "?")"
            return
        }
        window = key
        install()
        client.activate()
    }

    private static func describe(_ window: NSWindow) -> [String: Any] {
        [
            "window": String(describing: type(of: window)),
            "child": window.parent != nil,
            "first_responder": window.firstResponder.map { String(describing: type(of: $0)) } ?? "none",
        ]
    }

    private func install() {
        if observer == nil {
            // Last before the main run loop waits, after the turn's Core Animation commit: the key's turn is done.
            let made = MainRunLoopObserver.afterCommitObserver(activities: .beforeWaiting, order: CFIndex.max) { [weak self] _ in
                MainActor.assumeIsolated { self?.log.turnEnded(at: CACurrentMediaTime()) } // main-proof: an observer of the main run loop
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), made, .commonModes)
            observer = made
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let time = event.timestamp
                MainActor.assumeIsolated { self?.noteDispatched(eventTime: time) } // main-proof: a local event monitor runs on the main thread
                return event
            }
        }
    }

    /// A key-down reached the window's dispatch: if it is one of this run's letters, its time starts now.
    private func noteDispatched(eventTime: TimeInterval) {
        guard let index = posted.firstIndex(where: { abs($0 - eventTime) < 0.000_001 }) else { return }
        posted.remove(at: index)
        delivered += 1
        log.key(eventTime: eventTime)
    }

    private func frame(_ tick: FrameTick) -> Bool {
        if focusing > 0 {
            focusing -= 1
            guard NSApp.keyWindow?.parent != nil || focusing == 0 else { return true }
            focusing = 0
            begin()
            if window == nil { client.deactivate(); return false }
            return true // keys start on the next frame, the plan's first
        }
        log.frame(callbackAt: CACurrentMediaTime(), target: tick.targetTimestamp, refresh: tick.refreshInterval)
        guard let window, window.isKeyWindow else {
            if !plan.isDone { error = "the chat page stopped being the key window after \(letters + deletes) keys" }
            finish()
            return false
        }
        for key in plan.advance(by: tick.elapsed) { post(key, to: window) }
        if plan.isDone {
            tail += 1
            if log.pending.isEmpty || tail > Self.tailFrames { finish(); return false }
        }
        return true
    }

    private func post(_ key: KeyDrivePlan.Key, to window: NSWindow) {
        let (characters, code): (String, UInt16) = switch key {
        case .letter(let letter): (String(letter), KeyDrivePlan.keyCodes[letter] ?? 0)
        case .delete: ("\u{7f}", 51)
        }
        let now = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: now, windowNumber: window.windowNumber,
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
        if case .letter = key {
            letters += 1
            posted.append(now)
        } else {
            deletes += 1
        }
    }

    private func finish() {
        // A run cut short still takes its letters back out of the composer.
        if let window, letters > deletes, window.isKeyWindow {
            for _ in deletes..<letters { post(.delete, to: window) }
        }
        window = nil
        focusing = 0
        client.deactivate()
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private var report: [String: Any] {
        let latency = log.report
        var report: [String: Any] = [
            "driver": "measurement", "running": client.isActive, "focusing": focusing > 0, "letters": letters, "deletes": deletes,
            // Letters the window's dispatch got (the key monitor saw them); fewer than `letters` means the key router or
            // another window took some: those are not timed.
            "delivered": delivered, "count": plan.count, "interval_ms": plan.interval * 1_000, "target": target,
        ]
        for (from, to) in [("keys", "app_keys"), ("pending", "app_pending"), ("refresh_ms", "refresh_ms"),
                           ("dispatch_p50_ms", "app_dispatch_p50_ms"), ("dispatch_p99_ms", "app_dispatch_p99_ms"),
                           ("dispatch_max_ms", "app_dispatch_max_ms"), ("frame_p50_ms", "app_frame_p50_ms"),
                           ("frame_p95_ms", "app_frame_p95_ms"), ("frame_p99_ms", "app_frame_p99_ms"),
                           ("frame_max_ms", "app_frame_max_ms")] {
            report[to] = latency[from]
        }
        if let error { report["error"] = error }
        return report
    }
}

/// The driver's schedule: `count` letters, one every `interval` seconds from the first frame, then as many Deletes at
/// the same pace (unit-tested without a display).
public nonisolated struct KeyDrivePlan: Sendable, Equatable {
    enum Key: Sendable, Equatable {
        case letter(Character)
        case delete
    }

    static let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
    /// ANSI virtual key codes, as a US keyboard sends them.
    static let keyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    ]
    let count: Int
    let interval: Double
    private(set) var elapsed: Double = 0
    private(set) var issued = 0

    init(count: Int, interval: Double) {
        self.count = max(0, count)
        self.interval = interval
    }

    var isDone: Bool { issued >= 2 * count }

    /// The keys due once `dt` more seconds have passed (key `n` is due at `n × interval`; the first at the first frame).
    mutating func advance(by dt: Double) -> [Key] {
        defer { elapsed += max(0, dt) }
        var due: [Key] = []
        while !isDone, Double(issued) * interval <= elapsed + 1e-9 {
            due.append(issued < count ? .letter(Self.alphabet[issued % Self.alphabet.count]) : .delete)
            issued += 1
        }
        return due
    }
}
