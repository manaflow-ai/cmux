#if DEBUG || CMUX_BENCH_HOOKS
/// The flight recorder's in-memory ring (``PerfRecorder``), held under its one lock: the newest
/// ``PerfRecorder/ringCapacity`` records, the interned labels, and the activation and gesture state the records carry.
/// Its buffer is allocated once; an append is a copy into it.
nonisolated struct PerfRing: Sendable {
    /// What the store must do after an append (``PerfStore/wake(_:)``).
    enum Wake: Sendable {
        /// The first record since the last take: take them in a second.
        case arm
        /// The ring is half full: take them now.
        case now
    }

    private var events: [PerfEvent]
    /// Records appended since launch, and the count the store has taken.
    private(set) var written: UInt64 = 0
    private var taken: UInt64 = 0
    /// Records overwritten before the store took them.
    private(set) var lost: UInt64 = 0
    private var labels: [String] = [""]
    private var ids: [String: UInt16] = ["": 0]
    /// Labels the store has: a take hands over only the new ones.
    private var labelsTaken = 1
    /// When the app or a window last became active (uptime ns; 0: never), and whether a gesture began since.
    private var activatedAt: UInt64 = 0
    private var gestureSinceActivation = true
    /// The gesture on now (0: none), and when its last step began.
    private(set) var currentGesture: UInt32 = 0
    private(set) var lastStepAt: UInt64 = 0
    /// The current gesture's begin record (its first step's time, kind, mode and first flag).
    private var begin = PerfEvent(time: 0, kind: .gesture)

    init(capacity: Int) {
        events = Array(repeating: PerfEvent(time: 0, kind: .mark), count: capacity)
    }

    /// The id of `label`, added on first use (ids past `UInt16.max` share the last one).
    mutating func intern(_ label: String) -> UInt16 {
        if let id = ids[label] { return id }
        guard labels.count < Int(UInt16.max) else { return UInt16.max }
        let id = UInt16(labels.count)
        labels.append(label)
        ids[label] = id
        return id
    }

    /// Copies `event` in; says when the store must take the ring.
    mutating func append(_ event: PerfEvent) -> Wake? {
        let capacity = UInt64(events.count)
        events[Int(written % capacity)] = event
        written &+= 1
        if event.kind == .step { lastStepAt = event.time }
        let pending = written &- taken
        if pending > capacity {
            lost &+= 1
            taken &+= 1
        }
        if pending == 1 { return .arm }
        if pending == capacity / 2 { return .now }
        return nil
    }

    /// The records and labels appended since the last take.
    mutating func take() -> PerfBatch {
        let capacity = UInt64(events.count)
        var batch = PerfBatch()
        let count = Int(written &- taken)
        batch.events.reserveCapacity(count)
        for index in taken..<written { batch.events.append(events[Int(index % capacity)]) }
        taken = written
        if labelsTaken < labels.count {
            batch.firstLabel = labelsTaken
            batch.labels = Array(labels[labelsTaken...])
            labelsTaken = labels.count
        }
        batch.written = written
        batch.lost = lost
        return batch
    }

    /// The app or a window became active at `time`: the next gesture is the first since. A press that activates a
    /// window can begin its drag before AppKit posts the activation, so an activation at most
    /// ``PerfRecorder/lateActivationNanos`` after the current gesture's first step belongs to that gesture: when it was
    /// not first, returns its begin record again, flagged first, with `b` the ms the activation came after its first
    /// step (the summary and the jsonl readers keep a gesture's last begin record).
    @discardableResult
    mutating func activated(at time: UInt64) -> PerfEvent? {
        activatedAt = time
        guard currentGesture != 0, time >= begin.time, time - begin.time <= PerfRecorder.lateActivationNanos else {
            gestureSinceActivation = false
            return nil
        }
        gestureSinceActivation = true
        guard begin.flags & PerfEvent.firstSinceActivation == 0 else { return nil }
        begin.flags |= PerfEvent.firstSinceActivation
        begin.a = 0
        begin.b = Double(time - begin.time) / 1_000_000
        return begin
    }

    /// Gesture `gesture` began at `time`: whether it is the first since the last activation, and the ms since it
    /// (-1 when nothing was activated since launch).
    mutating func gestureBegan(_ gesture: UInt32, at time: UInt64) -> (first: Bool, sinceMilliseconds: Double) {
        currentGesture = gesture
        let first = !gestureSinceActivation
        gestureSinceActivation = true
        let since = activatedAt == 0 ? -1 : Double(time &- activatedAt) / 1_000_000
        begin = PerfEvent(time: time, kind: .gesture, flags: first ? PerfEvent.firstSinceActivation : 0, id: UInt64(gesture),
                          gesture: gesture, a: since)
        return (first, since)
    }

    /// The current gesture's kind and mode, for its begin record (``gestureBegan(_:at:)`` makes it).
    mutating func describeBegin(kind: PerfStepKind, mode: UInt16) -> PerfEvent {
        begin.stepKind = kind
        begin.name = mode
        return begin
    }

    mutating func gestureEnded(_ gesture: UInt32) {
        if currentGesture == gesture { currentGesture = 0 }
    }
}

/// What the store takes from the ring in one go.
nonisolated struct PerfBatch: Sendable {
    var events: [PerfEvent] = []
    /// The labels interned since the last take: ids `firstLabel ..< firstLabel + labels.count`.
    var firstLabel = 0
    var labels: [String] = []
    /// Records appended since launch, and overwritten before a take.
    var written: UInt64 = 0
    var lost: UInt64 = 0
}
#endif
