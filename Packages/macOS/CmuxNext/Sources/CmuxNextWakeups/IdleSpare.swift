/// One value made ahead of the key that needs it, as Chrome keeps a spare renderer for its next tab (TERMINAL CREATE
/// COST item 2: a New Column's pane views cost 3.5 ms of its key turn). ``take()`` hands it out in the key's turn and
/// makes nothing. Its owner calls ``fill()`` when the app is still (no layout motion, the key's frame committed); the
/// value is then made as one background task on the app's scheduler, which yields to the person's input.
///
/// ```swift
/// let spare = IdleSpare(owner: "PaneSpare", on: mainWork) { PaneController.Spare(services: services) }
/// let views = spare.take() ?? PaneController.Spare(services: services) // the key's turn
/// ```
@MainActor
public final class IdleSpare<Value> {
    /// Explicit lifecycle phase of the spare slot, eliminating invalid combinations of wanted/making/ready.
    public enum Phase: CustomStringConvertible {
        case unwanted
        case empty
        case making(generation: UInt64)
        case ready(Value)
        /// A value already built before `isWanted` became `false`: kept hidden until taken, dropped, or wanted again.
        case parked(Value)

        public var description: String {
            switch self {
            case .unwanted: "unwanted"
            case .empty: "empty"
            case .making: "making"
            case .ready: "ready"
            case .parked: "parked"
            }
        }
    }

    private let queue: FrameBatchQueue
    private let make: @MainActor () -> Value?
    private var nextGeneration: UInt64 = 0
    /// Current explicit phase of this spare slot.
    public private(set) var phase: Phase = .empty
    /// Stable lowercase phase label for accessibility and diagnostics.
    public var phaseLabel: String { phase.description }

    /// The value made ahead, if any (preserved when `isWanted` turns false on an already-built spare).
    public var ready: Value? {
        switch phase {
        case .ready(let value), .parked(let value): value
        case .unwanted, .empty, .making: nil
        }
    }

    /// Off: nothing is made, and a make already queued does nothing (motion runs, the owner is parked or gone).
    public var isWanted: Bool {
        get {
            switch phase {
            case .unwanted, .parked: false
            case .empty, .making, .ready: true
            }
        }
        set {
            if newValue {
                switch phase {
                case .unwanted: phase = .empty
                case .parked(let value): phase = .ready(value)
                case .empty, .making, .ready: break
                }
            } else {
                switch phase {
                case .empty, .making: phase = .unwanted
                case .ready(let value): phase = .parked(value)
                case .unwanted, .parked: break
                }
            }
        }
    }

    /// - Parameters:
    ///   - owner: names the background queue in the wakeup ledger and the watchdog's records.
    ///   - work: the app's main-thread scheduler.
    ///   - make: makes one value (nil: its owner is gone); runs as a background task, never in a key's turn.
    public init(owner: String, on work: MainWorkScheduler, make: @escaping @MainActor () -> Value?) {
        queue = FrameBatchQueue(owner: owner, budgeted: .background, on: work)
        self.make = make
    }

    // Generic main-actor class: no isolated deinit (swift-frontend 6.3.3 crashes on one in -O; check-concurrency).
    nonisolated deinit {}

    /// The value made ahead, or nil when none is ready. Makes nothing: the owner calls ``fill()`` once it is still.
    public func take() -> Value? {
        switch phase {
        case .ready(let value):
            phase = .empty
            return value
        case .parked(let value):
            phase = .unwanted
            return value
        case .unwanted, .empty, .making:
            return nil
        }
    }

    /// Drops the value made ahead (its owner hides).
    public func drop() {
        switch phase {
        case .ready: phase = .empty
        case .parked: phase = .unwanted
        case .unwanted, .empty, .making: break
        }
    }

    /// Makes the value as background work when none is ready and it is wanted.
    public func fill() {
        guard case .empty = phase else { return }
        nextGeneration &+= 1
        let generation = nextGeneration
        phase = .making(generation: generation)
        queue.enqueue { [weak self] in
            guard let self, case .making(let active) = phase, active == generation else { return }
            let value = make()
            guard case .making(let stillActive) = phase, stillActive == generation else { return }
            phase = value.map(Phase.ready) ?? .empty
        }
    }
}
