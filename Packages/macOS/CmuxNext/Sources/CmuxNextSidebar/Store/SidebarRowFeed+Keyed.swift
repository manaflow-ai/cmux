public import CmuxNextCompat

/// What a keyed row feed keeps: whether its rows still observe what they read, and the audit of that.
///
/// With ``observes`` off a row maps only when a writer names its workspace (``WorkspaceRowChanges``): no
/// observation is armed for it or for its listing, so a write wakes exactly the rows it names. With it on (debug
/// builds and tests) each row and each listing also observes its reads as before, and the feed compares the two: a
/// row that only an observation asked to map, and whose map then gave another row, is a write with no keyed source
/// (the same for a listing whose answer flipped). That is a **miss**: in a release build that row would have stayed
/// as it was. Misses are counted per workspace and told to ``onMiss``.
///
/// A name may come a frame after the write it tells of (a writer that reports from a later turn), and a row that
/// is current one frame late is not stale. So a row only an observation changed is first a suspect: a name of its
/// workspace before the end of the next frame clears it, and the flush after that frame counts what is left.
/// A miss is therefore counted one frame after the map that showed it.
///
/// What the audit cannot see: a write with no keyed source to a row that a writer names for another reason in the
/// same frame or the next one. The name maps the row, so nothing shows the write was unnamed. A name that comes
/// BEFORE its write, in an earlier frame, is a miss and is counted: the name's map read the old value.
@MainActor
final class SidebarRowKeyedInputs {
    let observes: Bool
    /// The changes the feed hears, to count a miss there too.
    weak var changes: WorkspaceRowChanges?
    var onMiss: (@MainActor (WorkspaceID) -> Void)?
    /// Asks the feed for a flush in the next frame, to settle a suspect.
    var wantsFlush: (() -> Void)?
    private(set) var misses: [WorkspaceID: Int] = [:]
    /// Suspects found outside a flush, and the ones the next flush counts unless a writer names them first.
    private var fresh: Set<WorkspaceID> = [], aging: Set<WorkspaceID> = []
    private var flushing = false

    init(observes: Bool) { self.observes = observes }

    /// Only an observation asked for the map of row `id` (or the run of its listing rule), and it came out changed.
    func suspect(_ id: WorkspaceID) {
        guard observes else { return }
        if flushing { aging.insert(id) } else { fresh.insert(id) }
        wantsFlush?()
    }

    /// A writer named row `id`.
    func named(_ id: WorkspaceID) {
        guard !fresh.isEmpty || !aging.isEmpty else { return }
        fresh.remove(id)
        aging.remove(id)
    }

    /// A writer said every row changed.
    func namedAll() {
        fresh.removeAll()
        aging.removeAll()
    }

    /// A flush begins: the suspects no writer named since the flush before are misses.
    func settle() {
        flushing = true
        for id in aging {
            misses[id, default: 0] += 1
            changes?.missed()
            onMiss?(id)
        }
        aging = fresh
        fresh.removeAll()
    }

    /// The flush ended: its suspects, and the ones found before it, are settled by the next.
    func flushed() {
        flushing = false
        if !aging.isEmpty { wantsFlush?() }
    }
}

/// What a row feed registers with the changes it hears, in place of itself: the feed's `deinit` does not run on
/// the main actor, and it can hand this to the main actor to be taken out of the hearers.
@MainActor
final class SidebarRowHearing {
    private weak var changes: WorkspaceRowChanges?

    func start(_ changes: WorkspaceRowChanges, _ hear: @escaping @MainActor (WorkspaceRowChanges.Change) -> Void) {
        stop()
        self.changes = changes
        changes.add(self, hear)
    }

    func stop() {
        changes?.remove(self)
        changes = nil
    }
}

extension SidebarRowFeed {
    /// Drives this feed's rows from `changes`: a row maps when a writer names its workspace, every row when one
    /// says all changed, and a listing rule (``lists(_:rule:)``) runs again the same way. `audits`: the rows and
    /// the listings also observe their reads and misses are counted (``keyMisses``); nil, a debug build audits and
    /// a release build does not. Call once, before the first pass (rows mapped before it map again).
    public func hears(_ changes: WorkspaceRowChanges, audits: Bool? = nil, onMiss: (@MainActor (WorkspaceID) -> Void)? = nil) {
        #if DEBUG
        let observes = audits ?? true
        #else
        let observes = audits ?? false
        #endif
        let keyed = SidebarRowKeyedInputs(observes: observes)
        (keyed.onMiss, keyed.changes) = (onMiss, changes)
        keyed.wantsFlush = { [weak self] in self?.scheduleFlush() }
        self.keyed = keyed
        hearing.start(changes) { [weak self] change in
            switch change {
            case let .workspaces(ids): for id in ids { self?.touched(WorkspaceID(id)) }
            case .all: self?.touchedAll()
            }
        }
        touchedAll()
    }

    /// Turns the audit of this keyed feed on or off (a bench build checks its keyed sources with it on): every row
    /// maps again and every listing rule runs again, so each observes its reads or none does. Switched off, every
    /// observation is removed here, at the switch, a parked row's and a parked listing's too (nothing maps those
    /// until their space shows): none is left to wake the feed for a write nobody named. The misses counted so far
    /// are dropped. Nothing happens in a feed that hears no changes.
    public func audit(_ on: Bool) {
        guard let old = keyed, old.observes != on else { return }
        let keyed = SidebarRowKeyedInputs(observes: on)
        (keyed.onMiss, keyed.changes, keyed.wantsFlush) = (old.onMiss, old.changes, old.wantsFlush)
        self.keyed = keyed
        touchedAll()
        if !on { disarmAll() }
    }

    /// Whether this feed audits its keyed changes now (false for a feed that hears none).
    public var audits: Bool { keyed?.observes == true }

    /// The rows an observation changed that no writer named, with how often (an audited keyed feed; else empty).
    /// A miss is counted one frame after the map that showed it (``SidebarRowKeyedInputs``).
    public var keyMisses: [WorkspaceID: Int] { keyed?.misses ?? [:] }
}
