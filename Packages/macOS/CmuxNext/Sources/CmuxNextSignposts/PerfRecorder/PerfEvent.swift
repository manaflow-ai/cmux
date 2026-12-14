/// One record of the dev build's performance flight recorder (``PerfRecorder``): a fixed-size value, so recording one is
/// a copy into a preallocated ring under one lock, with no allocation.
///
/// `time` is uptime nanoseconds (`DispatchTime.now().uptimeNanoseconds`, the clock of `NSEvent.timestamp`,
/// `CACurrentMediaTime` and `ProcessInfo.systemUptime`), so the jsonl lines up with a signpost trace and the unified
/// log. What `id`, `a` ... `d` hold depends on ``kind`` (``PerfLine`` writes them under their names).
public nonisolated struct PerfEvent: Sendable {
    /// What a record is.
    public enum Kind: UInt8, Sendable, CaseIterable {
        /// A gesture's first step (`id`: gesture; `flags`: ``PerfEvent/firstSinceActivation``; `a`: ms since the app
        /// or a window last became active, -1 if never; `b`: on a begin record written again because the activation
        /// came during the gesture, the ms it came after the first step; `name`: the mode it runs in), or its end
        /// (`flags`: ``PerfEvent/gestureEnded``; `a`: its steps).
        case gesture
        /// A resize step began (`id`: step; `a`: its pointer event's age in ms, -1 if unknown; `b`, `c`: the pointer, in
        /// screen points).
        case step
        /// One part of a step (`id`: step; `name`: the phase; `a`: ms since the step or the part began; `b`: a value of
        /// the phase: a fence's page outcome or the pages it still waited for).
        case phase
        /// A display frame during a gesture (`time`: its vsync; `id`: when the tick ran, uptime ns; `a`: the refresh
        /// period in ms; `b`, `c`: the pointer at the tick, in screen points).
        case tick
        /// A main-thread busy span over ``PerfRecorder/busyThresholdNanos`` (`time`: its end; `name`: the run-loop
        /// stage that took the most of it; `a`: its ms; `b`: ms before sleeping (layout, display, commit); `c`: ms
        /// outside the run loop (AppKit dispatching an event, a nested run returning); `d`: ms handling what woke it).
        case busy
        /// The app or a window became active or key, or stopped being (`name`; `id`: the window number, 0 for the app).
        case mark
        /// A resize sent a page a new size (`id`: the page; `a`, `b`: its width and height in points).
        case page
    }

    /// The flag on a ``Kind/gesture`` record: the first gesture since the app or a window last became active.
    public static let firstSinceActivation: UInt32 = 1
    /// The flag on a ``Kind/gesture`` record: the gesture ended (no step for ``PerfRecorder/gestureGapNanos``).
    public static let gestureEnded: UInt32 = 2
    /// The flag on a ``Kind/busy`` record: a resize step ran in the span.
    public static let stepped: UInt32 = 4

    public var time: UInt64
    public var kind: Kind
    /// The resize step's kind (``PerfStepKind``) for gesture, step and phase records.
    public var stepKind: PerfStepKind
    /// An interned label (``PerfRecorder/name(_:)``): the phase, the busy span's stage, the mark, the gesture's mode.
    public var name: UInt16
    public var flags: UInt32
    public var id: UInt64
    /// The gesture the record belongs to, 0 for none.
    public var gesture: UInt32
    public var a: Double
    public var b: Double
    public var c: Double
    public var d: Double

    public init(time: UInt64, kind: Kind, stepKind: PerfStepKind = .none, name: UInt16 = 0, flags: UInt32 = 0, id: UInt64 = 0,
                gesture: UInt32 = 0, a: Double = 0, b: Double = 0, c: Double = 0, d: Double = 0) {
        self.time = time
        self.kind = kind
        self.stepKind = stepKind
        self.name = name
        self.flags = flags
        self.id = id
        self.gesture = gesture
        self.a = a
        self.b = b
        self.c = c
        self.d = d
    }
}

/// What a resize step resizes (`ResizeStepTimes.StepKind` in CmuxNextDesign, which records them).
public nonisolated enum PerfStepKind: UInt8, Sendable, CaseIterable {
    /// Not a step's record.
    case none
    /// A window live resize (its corner or an edge): `ShellWindow.setFrame`.
    case window
    /// A pane divider, column edge or row edge drag: the layout's frame tick that writes the drag's newest pointer.
    case divider
    /// A pane spring's frame (a split, a close, a zoom, an equalize): the layout's frame tick that steps it.
    case spring

    /// The name the jsonl and `debug.perf` use.
    public var label: String {
        switch self {
        case .none: "none"
        case .window: "window"
        case .divider: "divider"
        case .spring: "spring"
        }
    }
}
