import Foundation

/// Which terminal gets a frame of its page drawn ahead, and when.
///
/// A terminal not opened in this launch, with no frame kept of its page, shows the Mac's screen
/// as plain text in its grid card: one colour, at the Mac's width. Its card should be the tab as
/// it would open, so the phone draws that page once without opening it: one terminal at a time
/// in a surface nobody sees, attached with no size (the Mac's terminal is never resized for a
/// preview), fed the Mac's screen, kept as the tab's frame and torn down
/// (`TerminalPreviewCapture`). This type only decides the order and the stops:
/// - only while the tab grid shows and rests: not while a finger scrolls it, not in a zoom, not
///   in the background, not in Low Power Mode, not when the phone is hot, and not for a while
///   after a memory warning;
/// - the cards the grid has built first, then the terminals nearest the open tab;
/// - never a tab the Mac parked (attaching would start its shell), one whose shell ended, or one
///   opened in this launch (its page draws its own frames);
/// - a tab with a frame newer than `fresh` is left alone, unless the Mac drew output since, and
///   then at most every `redraw`;
/// - a capture that brought nothing is tried again only after `retry`.
public struct TerminalPreviewSweep<ID: Hashable & Sendable>: Sendable {
    /// After the grid came to rest, before the first capture.
    public static var settle: Duration { .milliseconds(900) }
    /// Between two captures.
    public static var between: Duration { .milliseconds(400) }
    /// The longest one capture may take, attach to frame (seconds).
    public static var cap: Double { 2 }
    /// A frame newer than this is kept as it is (seconds).
    public static var fresh: Double { 300 }
    /// A terminal that keeps drawing gets a new frame at most this often (seconds).
    public static var redraw: Double { 10 }
    /// A capture that brought nothing is tried again after this (seconds).
    public static var retry: Double { 30 }
    /// After a memory warning nothing is captured for this long (seconds).
    public static var memoryHold: Double { 60 }

    public struct Conditions: Equatable, Sendable {
        /// The tab grid is on screen.
        public var gridShown: Bool
        /// A finger scrolls the grid, or it decelerates.
        public var scrolling: Bool
        /// The grid zooms into a page (the person opened a tab).
        public var zooming: Bool
        /// The app is in the foreground.
        public var sceneActive: Bool
        public var lowPower: Bool
        /// `ProcessInfo.ThermalState.serious` or worse.
        public var hot: Bool

        public init(gridShown: Bool = false, scrolling: Bool = false, zooming: Bool = false, sceneActive: Bool = true,
                    lowPower: Bool = false, hot: Bool = false) {
            self.gridShown = gridShown
            self.scrolling = scrolling
            self.zooming = zooming
            self.sceneActive = sceneActive
            self.lowPower = lowPower
            self.hot = hot
        }

        public var mayRun: Bool { gridShown && !scrolling && !zooming && sceneActive && !lowPower && !hot }
    }

    /// One tab of the workspace, in tab order.
    public struct Tab: Equatable, Sendable {
        public var id: ID
        /// A terminal whose shell runs on the Mac now: not parked, not ended.
        public var capturable: Bool
        /// Its page was opened in this launch.
        public var started: Bool
        /// The grid built its card (it is on screen or near it).
        public var built: Bool
        /// How old its kept frame is (seconds); nil with none.
        public var frameAge: Double?
        /// The Mac drew output in it after that frame.
        public var outputSince: Bool

        public init(id: ID, capturable: Bool, started: Bool = false, built: Bool = false, frameAge: Double? = nil,
                    outputSince: Bool = false) {
            self.id = id
            self.capturable = capturable
            self.started = started
            self.built = built
            self.frameAge = frameAge
            self.outputSince = outputSince
        }

        /// Whether a frame is drawn for it now.
        public var wantsFrame: Bool {
            guard capturable, !started else { return false }
            guard let frameAge else { return true }
            if frameAge >= TerminalPreviewSweep.fresh { return true }
            return outputSince && frameAge >= TerminalPreviewSweep.redraw
        }
    }

    /// The capture that is out; nil with none. Never more than one.
    public private(set) var inFlight: ID?
    private var triedAt: [ID: Double] = [:]
    private var heldUntil: Double = 0

    public init() {}

    /// The order frames are drawn in: built cards first, then the rest, each nearest the open
    /// tab first (the earlier of two equally near).
    public static func order(_ tabs: [Tab], active: Int) -> [ID] {
        let wanted = tabs.indices.filter { tabs[$0].wantsFrame && $0 != active }
        func near(_ a: Int, _ b: Int) -> Bool { (abs(a - active), a) < (abs(b - active), b) }
        return (wanted.filter { tabs[$0].built }.sorted(by: near) + wanted.filter { !tabs[$0].built }.sorted(by: near)).map { tabs[$0].id }
    }

    /// The terminal to draw a frame of now; nil when one is out, the conditions stop it, or
    /// none wants one. The caller starts its capture and says ``finished(_:drew:now:)``.
    public mutating func next(_ tabs: [Tab], active: Int, conditions: Conditions, now: Double) -> ID? {
        guard inFlight == nil, conditions.mayRun, now >= heldUntil else { return nil }
        let open = Set(tabs.map(\.id))
        triedAt = triedAt.filter { open.contains($0.key) }
        guard let id = Self.order(tabs, active: active).first(where: { id in triedAt[id].map { now - $0 >= Self.retry } ?? true })
        else { return nil }
        inFlight = id
        return id
    }

    /// Its capture ended. `drew`: with a frame; without one it waits `retry`.
    public mutating func finished(_ id: ID, drew: Bool, now: Double) {
        if inFlight == id { inFlight = nil }
        triedAt[id] = drew ? nil : now
    }

    /// The person opened a tab, or the conditions stopped the sweep: the capture that is out is
    /// given up at once and may be tried again. Returns it.
    @discardableResult
    public mutating func cancel() -> ID? {
        defer { inFlight = nil }
        return inFlight
    }

    /// The system warned of memory: nothing more for ``memoryHold``.
    public mutating func memoryWarning(now: Double) {
        heldUntil = now + Self.memoryHold
    }

    /// Seconds until the hold after a memory warning ends; nil when not held.
    public func heldFor(now: Double) -> Double? { now < heldUntil ? heldUntil - now : nil }
}
