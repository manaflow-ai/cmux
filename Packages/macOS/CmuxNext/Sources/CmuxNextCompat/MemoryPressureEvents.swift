/// The app's memory pressure level and the one place that reads it: one ``MemoryPressureSource`` feeds it, and each
/// subscriber is handed each level once, on the main actor (event-driven, nothing polls).
///
/// It owns the level (``level``), so nothing that holds work back under pressure keeps a copy of its own. A spare pool,
/// the next Cmd-N's workspace or a page host asks ``allowsWarming()`` at the moment it would make something, and while
/// the level is warning or critical that question reads the level again (one `sysctl`): the kernel's normal event goes
/// to some processes only, so an owner that waited for it stayed held for the whole run. A normal reading reaches every
/// subscriber in that one delivery, so every hold ends together, whichever owner asked.
///
/// A subscriber gets a level only when it differs from the last one it got: a repeated reading or event hands it
/// nothing (no second drop, no second report). One that subscribed after the level was read gets it at the next
/// reading. The kernel sends no event for the level the app starts under: the composition root reads it (``refresh()``),
/// and so does the first ``allowsWarming()``.
///
/// Deliveries never nest: a reading or event that comes while one runs (a subscriber asked ``allowsWarming()`` in its
/// handler) becomes the app's level at once and is handed out when that delivery's round ends, so no handler goes on
/// with an older level after a newer one, and every subscriber ends at the newest, whatever order the handlers run in.
///
/// Make one at the composition root with ``KernelMemoryPressureSource`` and inject it, so one source
/// serves every owner that reacts to pressure; a test passes a source it drives. Each subscriber keeps
/// the registration ``observe(_:)`` returns and stops when it releases it (on any thread) or cancels
/// it: a subscriber cancelled on the main actor gets no later event, not even later in a delivery
/// that is running, because cancelling removes the handler at once and each delivery looks a handler
/// up just before it calls it (see ``MainActorHandlers/call(_:)`` for a release on another thread).
/// The source starts in the init and is cancelled in the deinit.
///
/// ```swift
/// let memoryPressure = MemoryPressureEvents(source: KernelMemoryPressureSource())
/// pressureObservation = memoryPressure.observe { [weak self] level in level == .normal ? self?.refill() : self?.drop() }
/// guard memoryPressure.allowsWarming() else { return } // at the moment a spare would be made
/// ```
public final class MemoryPressureEvents: Sendable {
    private let handlers = MainActorHandlers<MemoryPressureLevel>()
    #if DEBUG || CMUX_BENCH_HOOKS
    let source: any MemoryPressureSource // internal: `debugOverride` (MemoryPressureOverride.swift) reads it
    #else
    private let source: any MemoryPressureSource
    #endif
    /// The app's level: the last one read or reported; nil before the first.
    private let current = KeptPressureLevel()
    /// Whether a delivery runs, and whether the level changed during its round.
    private let turn = DeliveryTurn()

    /// Starts `source`, handing each level it reports to the subscribers that do not have it yet.
    ///
    /// - Parameter source: The pressure source; ``KernelMemoryPressureSource`` in the app.
    public init(source: any MemoryPressureSource) {
        self.source = source
        source.start { [handlers, current, turn] level in MemoryPressureEvents.deliver(level, current: current, turn: turn, to: handlers) }
    }

    /// The app's memory pressure level: the last one read (``refresh()``, ``allowsWarming()``) or reported by the
    /// source; nil before the first.
    public var level: MemoryPressureLevel? { current.level }

    /// Whether the app's level is warning or critical (false before the first reading).
    public var isPressured: Bool { (level ?? .normal) != .normal }

    /// Calls `handler` on the main actor with each memory pressure level that differs from the last one it got, until
    /// the returned registration is released or cancelled. Its first level is the one read or reported next.
    ///
    /// - Parameter handler: Main-actor work for each new level (normal, warning or critical).
    /// - Returns: The registration; keep it in a stored property.
    public func observe(_ handler: @escaping @MainActor @Sendable (MemoryPressureLevel) -> Void)
        -> MainActorHandlerRegistration<MemoryPressureLevel> {
        let handed = KeptPressureLevel()
        return handlers.add { [current] level in
            // A level that a reading made during this delivery replaced goes to no one more: the newer one follows it.
            guard current.level == level, handed.keep(level) else { return }
            handler(level)
        }
    }

    /// Reads the level now from the source and hands it to each subscriber that does not have it yet.
    ///
    /// The kernel's event is not enough: it goes to some processes only (the largest first) and never
    /// reports the level a process starts under. The composition root calls this at start, and the
    /// hibernation before each pass; an owner that holds work back asks ``allowsWarming()`` instead. One
    /// `sysctl` read; nothing polls.
    @MainActor public func refresh() {
        guard let level = source.currentLevel() else { return }
        Self.deliver(level, current: current, turn: turn, to: handlers)
    }

    /// Whether work made ahead of the person (a spare page, the next Cmd-N's workspace) may be made now: the app's
    /// level is normal.
    ///
    /// Call it at the moment that work would be made or asked for. While the level is warning or critical, or not read
    /// yet, it reads the level first (``refresh()``: one `sysctl`), because the kernel's normal event can miss the app
    /// and none comes for the level it starts under; a normal reading reaches every subscriber in that one delivery, so
    /// every hold ends at once. Once the level is normal it reads nothing.
    ///
    /// Asked inside a delivery (a subscriber's handler), it answers with the level it just read, which the
    /// subscribers get when that delivery ends: the question is what may be made now, and the newest reading is the
    /// best answer to it.
    ///
    /// - Returns: True when the level is normal, or when the source cannot read it.
    @MainActor public func allowsWarming() -> Bool {
        levelForWarming() == .normal
    }

    /// The level a decision about work made ahead uses (how much a warm-up may make): ``level``, read again first
    /// while it is warning or critical, or not read yet, as ``allowsWarming()`` does.
    ///
    /// - Returns: The level; normal when the source cannot read it.
    @MainActor public func levelForWarming() -> MemoryPressureLevel {
        if level != .normal { refresh() }
        return level ?? .normal
    }

    /// Keeps `level` as the app's, then offers it to every subscriber (each skips a level it has).
    ///
    /// A level read or reported while a delivery runs is the app's at once but waits for that delivery to end: a
    /// nested delivery would finish first, and the handler that asked would then go on with the older level and keep
    /// it (workspace hibernation stayed at warning after a normal reading). The running delivery then hands out the
    /// app's newest level, again while the level changes during a round, up to ``rounds`` rounds.
    @MainActor private static func deliver(_ level: MemoryPressureLevel, current: KeptPressureLevel, turn: DeliveryTurn,
                                           to handlers: MainActorHandlers<MemoryPressureLevel>) {
        guard turn.begin(changing: current.keep(level)) else { return }
        defer { turn.end() }
        var next = level
        for _ in 0..<rounds {
            handlers.call(next)
            guard turn.takeArrival(), let newest = current.level else { return }
            next = newest
        }
    }

    /// The most rounds one delivery runs. A round after the first runs only when the level changed during the one before,
    /// and holders read only while the level is not normal (hibernation once per pass), so two or three rounds settle
    /// every real sequence. Past the bound the app's level is still the newest one read, and the next
    /// reading hands it to the subscribers that lack it.
    private static let rounds = 4

    deinit {
        source.cancel()
    }
}

/// One memory pressure level kept across deliveries: the app's (``MemoryPressureEvents/level``) or the last one a
/// subscriber was handed.
private final class KeptPressureLevel: Sendable {
    // Lock carve-out: written on the main actor only (deliveries); the lock makes the box Sendable for the `@Sendable`
    // handlers that capture it and lets `MemoryPressureEvents.level` be read on any thread. O(1) sections, no calls.
    private let value = Mutex<MemoryPressureLevel?>(nil)

    var level: MemoryPressureLevel? { value.withLock { $0 } }

    /// Keeps `level`; true when it differs from the one kept before.
    @discardableResult
    func keep(_ level: MemoryPressureLevel) -> Bool {
        value.withLock { kept in
            defer { kept = level }
            return kept != level
        }
    }
}

/// Whether a delivery runs now, and whether the app's level changed during its round (``MemoryPressureEvents`` hands the
/// newest level out when the round ends, never inside it).
private final class DeliveryTurn: Sendable {
    // Lock carve-out: used on the main actor only (deliveries); the lock makes the box Sendable for the `@Sendable`
    // source closure that captures it. O(1) sections, no calls.
    private let state = Mutex<(running: Bool, arrived: Bool)>((false, false))

    /// Starts a delivery: true when none runs; false when one does, which then hands out the app's level again when
    /// `changing` (the level just kept differs from the one before).
    func begin(changing: Bool) -> Bool {
        state.withLock { state in
            guard !state.running else {
                state.arrived = state.arrived || changing
                return false
            }
            state = (true, false)
            return true
        }
    }

    /// Whether the app's level changed during the running round (and forgets it).
    func takeArrival() -> Bool {
        state.withLock { state in
            defer { state.arrived = false }
            return state.arrived
        }
    }

    /// Ends the delivery.
    func end() {
        state.withLock { $0 = (false, false) }
    }
}
