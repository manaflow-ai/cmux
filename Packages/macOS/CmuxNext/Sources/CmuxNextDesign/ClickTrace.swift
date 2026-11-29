public import AppKit
import CmuxNextWakeups
import CmuxNextDesignTokens

/// Where each of the person's clicks went, in every build (`cmux app clicks`, control method `input.clicks`).
///
/// Leo, 2026-11-22: "for some reason i cant click into the composer of the gui chat to focus on it rn". It passed on
/// its own two minutes later, and a release build had kept nothing that said where those clicks went (#49788). Now
/// each press records one line: the window AppKit gave it (its class and number: a page window, a divider catcher
/// panel, the overlay panel, the cmux window), whether the overlay panel took it from the window under it and where
/// a catcher or the overlay forwarded it, what each Chromium page did with the focus grant the click asked for
/// (granted, kept for a first-frame hold or a motion, skipped), and the key window and first responder once AppKit
/// dispatched it. No text, no title, no URL: class names, window numbers, rounded points and tab ids.
///
/// One per cmux window, owned by its ``WindowOverlayHost`` (`clickTrace`); `input.clicks` merges every window's.
/// Bounded: a ring of ``capacity`` presses; a page grant attaches to the newest press only within 1.5 s.
/// The ring and its rules are cmux-design-core's (`window::click_trace`); this class reads AppKit and keeps the state.
@MainActor
public final class ClickTrace {
    /// One press.
    public struct Entry: Codable, Equatable, Sendable {
        public var seq: UInt64
        /// Wall-clock time of the press, ISO 8601 with milliseconds.
        public var at: String
        /// `left`, `right` or `other`.
        public var button: String
        /// The press in screen points, rounded.
        public var x: Int
        public var y: Int
        /// The class of the window AppKit dispatched the press to (`CefNSWindow`, `DividerMousePanel`, ...).
        public var window: String
        public var windowNumber: Int
        /// The overlay panel took the press from the window under it (a toast, a dialog, an agent's cursor tag).
        public var overlayTook: Bool = false
        /// The window a catcher panel or the overlay forwarded the press to.
        public var forwardedTo: String?
        public var forwardedToNumber: Int?
        /// Each Chromium page focus grant the press led to: `tab: outcome`.
        public var pageGrants: [String] = []
        /// Once AppKit dispatched the press: the key window's class and number, and the first responder's class.
        public var keyWindow: String?
        public var keyWindowNumber: Int?
        public var firstResponder: String?

        enum CodingKeys: String, CodingKey {
            case seq, at, button, x, y, window
            case windowNumber = "window_number"
            case overlayTook = "overlay_took"
            case forwardedTo = "forwarded_to"
            case forwardedToNumber = "forwarded_to_number"
            case pageGrants = "page_grants"
            case keyWindow = "key_window"
            case keyWindowNumber = "key_window_number"
            case firstResponder = "first_responder"
        }
    }

    /// The control method `cmux app clicks` reads (`CLICKS_METHOD` in cmux-tui's cli/app.rs; a test holds the two equal).
    nonisolated public static let controlMethod = "input.clicks"

    /// What `input.clicks` answers: the newest presses, oldest first, and how many the ring holds.
    public struct Report: Codable, Equatable, Sendable {
        public var capacity: Int
        public var clicks: [Entry]
    }

    public func report(limit: Int?) -> Report {
        Self.report([self], limit: limit)
    }

    /// Several windows' presses as one list, oldest first (by time), the newest `limit` of them.
    public static func report(_ traces: [ClickTrace], limit: Int?) -> Report {
        DesignCore().value("window.clickReport", ReportRequest(traces: traces.map(\.state), limit: limit),
                           else: Report(capacity: capacity, clicks: []))
    }

    /// How many presses the ring holds (cmux-design-core `window::click_trace::CAPACITY`).
    public static let capacity = DesignCore().value("window.clickReport", ReportRequest(traces: [], limit: nil), as: Report.self,
                                                    else: Report(capacity: 200, clicks: [])).capacity // 200: Rust's CAPACITY; a ring needs one above 0

    /// The ring in cmux-design-core's shape (`window::click_trace::ClickTrace`).
    struct State: Codable {
        struct Open: Codable {
            var index: Int
            var uptime: TimeInterval
            var timestamp: TimeInterval
        }

        var ring: [Entry] = []
        var head = 0
        var nextSeq: UInt64 = 1
        var open: Open?
    }

    /// The ring's storage. Each step's rule runs in cmux-design-core on the newest press alone (a step reads and
    /// changes only that one), so a click costs the same with 1 press kept as with 200; the reply's entry goes back in
    /// its slot here.
    private var state = State()
    private let clock: () -> TimeInterval
    private let now: () -> Date

    public init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, now: @escaping () -> Date = Date.init) {
        self.clock = clock
        self.now = now
    }

    private var monitor: Any?

    /// Records every press that reaches `window`, one of its child windows (a page, a divider catcher) or its overlay
    /// panel, from now on (its ``WindowOverlayHost`` starts it; idempotent). The monitor sees a press as it is
    /// dequeued, before any window or the overlay panel's own monitor handles it, and returns it unchanged; where the
    /// keyboard went is read after the next frame commit, after the press's dispatch and its focus changes.
    func startMonitoring(window: NSWindow, panel: NSWindow) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self, weak window, weak panel] event in
            guard let self, let window, let source = event.window,
                  source === window || source.parent === window || source === panel else { return event }
            self.press(event, window: source)
            let timestamp = event.timestamp
            AfterFrameCommit().run { [weak self] in self?.settled(timestamp: timestamp, keyWindow: NSApp.keyWindow) }
            return event
        }
    }

    /// The window closed: no more presses are recorded.
    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    public static func isPress(_ type: NSEvent.EventType) -> Bool {
        DesignCore().value("window.clickButton", KindRequest(kind: type.pressKind), as: ButtonReply.self,
                           else: ButtonReply(isPress: false, button: "other")).isPress
    }

    /// A press came (``startMonitoring(window:panel:)``), or the overlay took one before dispatch (``overlayTook(_:from:panel:)``).
    /// A second report of the same event (same timestamp) adds no line.
    public func press(_ event: NSEvent, window: NSWindow?) {
        guard Self.isPress(event.type) else { return } // a drag or release changes nothing: no ring goes out
        let screen = window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? event.locationInWindow
        apply(.press(Press(event, at: screen, window: window), uptime: clock(), at: Self.stamp(now())))
    }

    /// A press coordinate as a whole screen point, never a trap. `Int(_:)` traps on NaN, an infinity or a value past
    /// Int's range, and a posted or synthesized press can carry one: Nightly 4518008579501 and every Nightly after it
    /// died with SIGTRAP in `press` 3 s after its first window on each onboarding walk (cmuxterm-hq
    /// onboarding_golden_path_probe gone_why), when CuaDriver pressed Meet Chief's buttons. A point that is not a
    /// finite number records as 0; one past the range records as the nearest bound (cmux-design-core
    /// `window::click_trace::point`).
    nonisolated static func point(_ value: CGFloat) -> Int {
        DesignCore().value("window.clickPoint", PointRequest(value: Press.wire(value)), else: 0)
    }

    /// The overlay panel took a press that the window server gave to `source` (`WindowOverlayHost.takeEventFromBelow`).
    public func overlayTook(_ event: NSEvent, from source: NSWindow?, panel: NSWindow) {
        guard Self.isPress(event.type) else { return } // every drag the overlay takes comes here
        let screen = source.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? event.locationInWindow
        apply(.overlayTook(Press(event, at: screen, window: source), panel: WindowRef(panel), uptime: clock(),
                           at: Self.stamp(now())))
    }

    /// A catcher panel or the overlay panel sent the newest press on to `target`.
    public func forwarded(_ event: NSEvent, to target: NSWindow) {
        guard Self.isPress(event.type) else { return } // every forwarded drag comes here
        apply(.forwarded(kind: event.type.pressKind, timestamp: Press.key(event.timestamp), target: WindowRef(target)))
    }

    /// A Chromium page's focus grant ran (`CEFTab.grantFocus`): `outcome` is `granted`, `skipped: has the keys`,
    /// `kept: first-frame hold` or `kept: motion`. It attaches to the newest press within the grant window
    /// (`window::click_trace::GRANT_WINDOW`, 1.5 s).
    public func pageGrant(tab: String, outcome: String) {
        apply(.pageGrant(tab: tab, outcome: outcome, uptime: clock()))
    }

    /// AppKit dispatched the press (the newest, else no line changes): where the keyboard is now.
    public func dispatched(_ event: NSEvent, keyWindow: NSWindow?) {
        guard Self.isPress(event.type) else { return }
        apply(.dispatched(kind: event.type.pressKind, timestamp: Press.key(event.timestamp), keyWindow: keyWindow.map(KeyWindow.init)))
    }

    func settled(timestamp: TimeInterval, keyWindow: NSWindow?) {
        apply(.settled(timestamp: Press.key(timestamp), keyWindow: keyWindow.map(KeyWindow.init)))
    }

    /// The newest `limit` presses (all when nil), oldest first.
    public func entries(limit: Int? = nil) -> [Entry] {
        DesignCore().value("window.clickEntries", EntriesRequest(trace: state, limit: limit), else: [])
    }

    /// Runs `step` on the newest press (cmux-design-core `window.clickTraceStep`) and puts its reply back: a recorded
    /// press goes in the next slot of the ring, a change to the newest press back in that press's slot.
    private func apply(_ step: Step) {
        let open = state.open.flatMap { open in state.ring.indices.contains(open.index) ? open : nil }
        let view = State(ring: open.map { [state.ring[$0.index]] } ?? [], head: 0, nextSeq: state.nextSeq,
                         open: open.map { State.Open(index: 0, uptime: $0.uptime, timestamp: $0.timestamp) })
        let reply: State = DesignCore().value("window.clickTraceStep", StepRequest(trace: view, steps: [step]), else: view) // the view back: no change
        if reply.nextSeq != state.nextSeq, let entry = reply.ring.last, let newest = reply.open {
            let index: Int
            if state.ring.count < Self.capacity {
                state.ring.append(entry)
                index = state.ring.count - 1
            } else {
                index = state.head
                state.ring[index] = entry
                state.head = (state.head + 1) % Self.capacity
            }
            state.nextSeq = reply.nextSeq
            state.open = State.Open(index: index, uptime: newest.uptime, timestamp: newest.timestamp)
        } else if let open, let entry = reply.ring.first {
            state.ring[open.index] = entry
        }
    }

    static func stamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

// MARK: The ops' requests (cmux-design-core `window::click_trace`)

extension ClickTrace {
    struct WindowRef: Encodable {
        var name: String
        var number: Int

        @MainActor init(_ window: NSWindow) {
            name = String(describing: type(of: window))
            number = window.windowNumber
        }
    }

    struct KeyWindow: Encodable {
        var name: String
        var number: Int
        var firstResponder: String?

        @MainActor init(_ window: NSWindow) {
            name = String(describing: type(of: window))
            number = window.windowNumber
            firstResponder = window.firstResponder.map { String(describing: type(of: $0)) }
        }
    }

    struct Press: Encodable {
        var kind: String
        var timestamp: TimeInterval
        var x: Double
        var y: Double
        var window: WindowRef?

        @MainActor init(_ event: NSEvent, at screen: NSPoint, window: NSWindow?) {
            kind = event.type.pressKind
            timestamp = Self.key(event.timestamp)
            x = Self.wire(screen.x)
            y = Self.wire(screen.y)
            self.window = window.map(WindowRef.init)
        }

        /// A coordinate as JSON carries it: JSON has no NaN or infinity, and the rule reads one as 0
        /// (`window::click_trace::point`), so a value that is no finite number goes as 0.
        static func wire(_ value: CGFloat) -> Double {
            value.isFinite ? Double(value) : 0
        }

        /// An event timestamp as the ring compares it: whole microseconds, so the value reads back as the very
        /// `Double` sent through JSON both ways (the timestamp is only ever compared for equality, never shown).
        static func key(_ timestamp: TimeInterval) -> TimeInterval {
            guard timestamp.isFinite else { return 0 }
            return (timestamp * 1_000_000).rounded() / 1_000_000
        }
    }

    enum Step: Encodable {
        case press(Press, uptime: TimeInterval, at: String)
        case overlayTook(Press, panel: WindowRef, uptime: TimeInterval, at: String)
        case forwarded(kind: String, timestamp: TimeInterval, target: WindowRef)
        case pageGrant(tab: String, outcome: String, uptime: TimeInterval)
        case dispatched(kind: String, timestamp: TimeInterval, keyWindow: KeyWindow?)
        case settled(timestamp: TimeInterval, keyWindow: KeyWindow?)

        enum CodingKeys: String, CodingKey {
            case op, press, panel, uptime, at, kind, timestamp, target, tab, outcome, keyWindow
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .press(press, uptime, at):
                try container.encode("press", forKey: .op)
                try container.encode(press, forKey: .press)
                try container.encode(uptime, forKey: .uptime)
                try container.encode(at, forKey: .at)
            case let .overlayTook(press, panel, uptime, at):
                try container.encode("overlayTook", forKey: .op)
                try container.encode(press, forKey: .press)
                try container.encode(panel, forKey: .panel)
                try container.encode(uptime, forKey: .uptime)
                try container.encode(at, forKey: .at)
            case let .forwarded(kind, timestamp, target):
                try container.encode("forwarded", forKey: .op)
                try container.encode(kind, forKey: .kind)
                try container.encode(timestamp, forKey: .timestamp)
                try container.encode(target, forKey: .target)
            case let .pageGrant(tab, outcome, uptime):
                try container.encode("pageGrant", forKey: .op)
                try container.encode(tab, forKey: .tab)
                try container.encode(outcome, forKey: .outcome)
                try container.encode(uptime, forKey: .uptime)
            case let .dispatched(kind, timestamp, keyWindow):
                try container.encode("dispatched", forKey: .op)
                try container.encode(kind, forKey: .kind)
                try container.encode(timestamp, forKey: .timestamp)
                try container.encode(keyWindow, forKey: .keyWindow)
            case let .settled(timestamp, keyWindow):
                try container.encode("settled", forKey: .op)
                try container.encode(timestamp, forKey: .timestamp)
                try container.encode(keyWindow, forKey: .keyWindow)
            }
        }
    }

    struct StepRequest: Encodable {
        var trace: State
        var steps: [Step]
    }

    struct EntriesRequest: Encodable {
        var trace: State
        var limit: Int?
    }

    struct ReportRequest: Encodable {
        var traces: [State]
        var limit: Int?
    }

    struct PointRequest: Encodable {
        var value: Double
    }

    struct KindRequest: Encodable {
        var kind: String
    }

    struct ButtonReply: Decodable {
        var isPress: Bool
        var button: String
    }
}
