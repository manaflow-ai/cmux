import Foundation
#if canImport(os)
import os
#endif

/// The large part of a workspace row, read only for the workspaces in use: its tabs, its panes
/// and its screens. Everything a list of every workspace sorts, groups, counts and draws a
/// collapsed row from stays in `Workspace` itself.
struct WorkspacePayload: Codable, Hashable, Sendable {
    var tabs: [WorkspaceTab] = []
    var layout: WorkspaceLayout?
    var screens: [MacScreen] = []

    var isEmpty: Bool { tabs.isEmpty && layout == nil && screens.isEmpty }
}

/// What every workspace keeps in memory of each of its tabs, whether or not the tabs
/// themselves wait on disk: enough to say which tabs are open and which are agents, for what
/// reads every workspace of a Mac on each of its changes.
public struct WorkspaceTabStub: Hashable, Sendable {
    public let id: String
    public let kind: WorkspaceTab.Kind
    public let harness: String?
    public let agentStatus: WorkspaceTab.AgentStatus?
    /// An agent tab's title and what it works on (`WorkspaceTab.task`), which the Workspaces
    /// list's search reads of every workspace. Nil for other tabs.
    public let agentTitle: String?
    public let agentTask: String?

    public var isAgent: Bool { kind == .agent || harness != nil }

    init(_ tab: WorkspaceTab) {
        id = tab.id
        kind = tab.kind
        harness = tab.harness
        agentStatus = tab.agentStatus
        agentTitle = tab.isAgent ? tab.title : nil
        agentTask = tab.isAgent ? tab.task : nil
    }
}

extension Sequence<Workspace> {
    /// The tab with this id in any of the workspaces: found by what each workspace keeps in
    /// memory of its tabs, so only the workspace that has it reads its tabs.
    public func tab(id: String) -> WorkspaceTab? {
        for workspace in self where workspace.tabStubs.contains(where: { $0.id == id }) {
            if let tab = workspace.tabs.first(where: { $0.id == id }) { return tab }
        }
        return nil
    }
}

/// Holds one `WorkspacePayload` for every copy of the workspace row that has it: the Mac's
/// tree, the app's store, the list's models and the launch cache all point at the same holder,
/// so the payload is in memory once, and leaves memory for all of them at once.
///
/// A payload never changes (a row that changes gets a new holder). The holders used longest ago,
/// past `WorkspacePayloads`' window, have theirs written to this run's database and dropped;
/// reading one back happens here, where it is asked for, so no reader ever sees a workspace
/// without its tabs.
final class WorkspacePayloadBox: @unchecked Sendable {
    /// The key of its copy on disk; 0 for the one empty holder, which is never written.
    let id: UInt64
    /// The payload's hash: two holders with the same one hold the same payload.
    let hash: Int
    let stubs: [WorkspaceTabStub]

    struct State: Sendable {
        var payload: WorkspacePayload?
        /// When it was read last (`WorkspacePayloads.clock`).
        var used: UInt64
        /// The database holds it.
        var stored = false
        /// The database could not give it back: `payload` is empty in its place.
        var lost = false
    }

    let state: OSAllocatedUnfairLock<State>

    /// The holder of a workspace with no tabs, panes or screens (never registered, never evicted).
    static let empty = WorkspacePayloadBox(WorkspacePayload(), id: 0, hash: WorkspacePayload().hashValue)

    /// The holder of `payload`: the one that already holds the same payload when there is one
    /// (a Mac's list read again builds every row again, and most of them did not change), so
    /// the same contents are in memory, and on disk, once.
    static func make(_ payload: WorkspacePayload) -> WorkspacePayloadBox {
        guard !payload.isEmpty else { return empty }
        let hash = payload.hashValue
        let payloads = WorkspacePayloads.shared
        if let same = payloads.holder(hash: hash), payloads.keeps(same, holding: payload) { return same }
        let box = WorkspacePayloadBox(payload, id: payloads.nextID(), hash: hash)
        payloads.add(box)
        return box
    }

    private init(_ payload: WorkspacePayload, id: UInt64, hash: Int) {
        self.id = id
        self.hash = hash
        stubs = payload.tabs.map(WorkspaceTabStub.init)
        state = OSAllocatedUnfairLock(initialState: State(payload: payload, used: WorkspacePayloads.clock()))
    }

    deinit {
        guard id != 0 else { return }
        let last = state.withLock { $0 }
        WorkspacePayloads.shared.remove(id, hash: hash, inMemory: last.payload != nil, stored: last.stored)
    }

    /// The disk could not give the payload back: it reads as empty until the Mac's next list.
    var isLost: Bool { WorkspacePayloads.lostSome && state.withLock { $0.lost } }

    /// The payload: from memory, else read back from disk (and kept, as used just now).
    var payload: WorkspacePayload {
        let now = WorkspacePayloads.clock()
        let held = state.withLock { state -> WorkspacePayload? in
            state.used = now
            return state.payload
        }
        return held ?? WorkspacePayloads.shared.readBack(self, ahead: false)
    }
}

extension WorkspacePayloadBox: Hashable {
    /// By hash, so comparing two rows never reads a payload back from disk. A holder whose
    /// payload the disk lost equals only itself: the same row from the Mac's next list takes its place.
    static func == (a: WorkspacePayloadBox, b: WorkspacePayloadBox) -> Bool {
        if a === b { return true }
        guard a.hash == b.hash else { return false }
        return !a.isLost && !b.isLost
    }
    func hash(into hasher: inout Hasher) { hasher.combine(hash) }
}

/// The window of workspace payloads kept in memory, and this run's database for the rest.
///
/// The `window` payloads used last stay in memory; past it, the ones not used for `idle`
/// seconds are written (once: a payload never changes) and dropped, off the main thread. A
/// payload is read back where it is asked for (`WorkspacePayloadBox.payload`, about a tenth of
/// a millisecond), or ahead of the need by `prepare` (the Workspaces list, for the pages its
/// scroll is about to reach), off the main thread.
///
/// The database is a cache for this run (Caches, deleted at the next launch). A payload it
/// cannot give back comes back empty and `onLost` is told, to ask the Macs for their lists again.
public final class WorkspacePayloads: @unchecked Sendable {
    public static let shared = WorkspacePayloads()

    /// What the payloads cost right now, for the performance dashboard.
    public struct Stats: Sendable, Equatable {
        /// Payloads in memory, payloads only on disk, and the database's size.
        public var memoryRows = 0
        public var diskRows = 0
        public var diskBytes = 0
        /// Payloads read back where they were asked for, read back ahead of the need, written,
        /// and not given back by the disk.
        public var reads = 0
        public var prepared = 0
        public var writes = 0
        public var lost = 0
        /// Time reading back where asked (the caller waited), ahead of the need, and writing (ns).
        public var readNanos: UInt64 = 0
        public var preparedNanos: UInt64 = 0
        public var writeNanos: UInt64 = 0
        /// The slowest read the caller waited for since `takeSlowestRead`.
        public var slowestReadNanos: UInt64 = 0

        public init() {}
    }

    private struct Weak: @unchecked Sendable {
        weak var box: WorkspacePayloadBox?
    }

    /// The holder of a payload by the payload's hash, with its id: a holder that is going away
    /// removes its own entry by id, without loading the holder that may have taken its place.
    private struct Same: @unchecked Sendable {
        weak var box: WorkspacePayloadBox?
        let id: UInt64
    }

    private struct Registry: Sendable {
        var boxes: [UInt64: Weak] = [:]
        var same: [Int: Same] = [:]
        /// Payloads leave memory. False from the first one the disk fails to take or give back.
        var evicting = true
        var nextID: UInt64 = 1
        /// Stored payloads whose holder is gone: deleted with the next write.
        var dead: [UInt64] = []
        var passPending = false
        var window = WorkspacePayloads.defaultWindow
        var stats = Stats()
        var lostAt: UInt64 = 0
        /// A loss inside the ten seconds after `lostAt` is told when they are over.
        var lostWaiting = false
        var onLost: (@Sendable () -> Void)?
    }

    /// Payloads kept in memory: ten of the Workspaces list's pages.
    public static let defaultWindow = 1_000
    /// A payload used this recently is not dropped.
    static let idle: UInt64 = 2_000_000_000
    /// Payloads written in one transaction.
    static let batch = 256

    private let registry = OSAllocatedUnfairLock(initialState: Registry())
    private let queue = DispatchQueue(label: "dev.cmux.mobile.workspace-payloads", qos: .utility)
    private let ahead = DispatchQueue(label: "dev.cmux.mobile.workspace-payloads.ahead", qos: .userInitiated)
    private let directory: URL
    /// On `queue` only.
    private var writer: SQLiteFile?
    private var diskFailed = false
    /// The reading connection, one reader at a time.
    private let readLock = NSLock()
    private var reader: SQLiteFile?

    static func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// A pane's ratio that is not a number is written as a word, so the payload still goes to disk.
    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }

    /// The disk failed to give some payload back in this run (set once).
    static var lostSome: Bool { lostFlag.withLock { $0 } }
    private static let lostFlag = OSAllocatedUnfairLock(initialState: false)
    /// Between two tellings of `onLost`.
    private static let lostPause: UInt64 = 10_000_000_000

    /// `directory`: where the database goes (tests); nil is this run's folder in Caches.
    init(directory: URL? = nil) {
        self.directory = directory ?? WorkspaceRowFolder.current
        if directory == nil { WorkspaceRowFolder.purgeEarlierRuns() }
        registry.withLock { $0.window = Self.chosenWindow() }
    }

    /// The developer switch `workspaces.rowWindow`: how many payloads stay in memory (`.max`: all).
    private static func chosenWindow() -> Int {
        switch DevSwitch.workspacesRowWindow.current() {
        case "off": .max
        case let value: Int(value).map { max(1, $0) } ?? defaultWindow
        }
    }

    public var stats: Stats { registry.withLock { $0.stats } }

    /// The slowest read a caller waited for since the last call (the dashboard asks once a second).
    public func takeSlowestRead() -> UInt64 {
        registry.withLock { registry in
            defer { registry.stats.slowestReadNanos = 0 }
            return registry.stats.slowestReadNanos
        }
    }

    /// Told when the disk could not give a payload back, at most once every ten seconds: ask the
    /// Macs for their whole lists again (every row of a new list holds its payload).
    public func onLost(_ handler: (@Sendable () -> Void)?) {
        // The handler it replaces is released after the lock, not under it.
        let earlier = registry.withLock { registry -> (@Sendable () -> Void)? in
            defer { registry.onLost = handler }
            return registry.onLost
        }
        _ = earlier
    }

    // MARK: Holders

    func nextID() -> UInt64 {
        registry.withLock { registry in
            defer { registry.nextID += 1 }
            return registry.nextID
        }
    }

    /// The holder of the payload with this hash, when one is alive. It is retained here and
    /// released by the caller, outside the lock.
    func holder(hash: Int) -> WorkspacePayloadBox? {
        registry.withLock { $0.same[hash]?.box }
    }

    /// Whether `box` stands for `payload`, which a caller just built and `box` already holds.
    /// False for a holder whose payload the disk lost: the row takes a new holder, so whoever
    /// showed it empty sees it change. After a loss anywhere, a holder that waits on disk takes
    /// `payload` back into memory here instead of trusting the disk with it again.
    func keeps(_ box: WorkspacePayloadBox, holding payload: WorkspacePayload) -> Bool {
        guard Self.lostSome else { return true }
        let now = Self.clock()
        let (kept, filled) = box.state.withLock { state -> (Bool, Bool) in
            if state.lost { return (false, false) }
            guard state.payload == nil else { return (true, false) }
            state.payload = payload
            state.used = now
            return (true, true)
        }
        if filled {
            note {
                $0.memoryRows += 1
                $0.diskRows -= 1
            }
        }
        return kept
    }

    func add(_ box: WorkspacePayloadBox) {
        let schedule = registry.withLock { registry -> Bool in
            registry.boxes[box.id] = Weak(box: box)
            registry.same[box.hash] = Same(box: box, id: box.id)
            registry.stats.memoryRows += 1
            return Self.wantsPass(&registry)
        }
        if schedule { schedulePass() }
    }

    func remove(_ id: UInt64, hash: Int, inMemory: Bool, stored: Bool) {
        let schedule = registry.withLock { registry -> Bool in
            registry.boxes[id] = nil
            if registry.same[hash]?.id == id { registry.same[hash] = nil }
            if inMemory { registry.stats.memoryRows -= 1 } else { registry.stats.diskRows -= 1 }
            guard stored else { return false }
            registry.dead.append(id)
            // Rows nobody holds are deleted in batches, whether or not memory is over its window.
            guard registry.dead.count >= Self.batch * 4, !registry.passPending else { return false }
            registry.passPending = true
            return true
        }
        if schedule { schedulePass() }
    }

    /// Whether a pass should be scheduled now (and notes that one is).
    private static func wantsPass(_ registry: inout Registry) -> Bool {
        guard registry.evicting, registry.stats.memoryRows > registry.window, !registry.passPending else { return false }
        registry.passPending = true
        return true
    }

    private func schedulePass() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in pass() }
    }

    /// One pass now, waited for, that takes every payload past the window whether or not it is
    /// idle (the disk test reads them back and compares).
    public func passNow() {
        queue.sync { pass(idle: 0) }
    }

    // MARK: Reading back

    /// The payload of `box` from disk, kept in memory from now. `ahead`: read before it was
    /// asked for, off the caller's thread.
    func readBack(_ box: WorkspacePayloadBox, ahead: Bool) -> WorkspacePayload {
        let began = Self.clock()
        let data = readLock.withLock { () -> Data? in
            reader?.first("SELECT data FROM payload WHERE id = ?", [.int(Int(box.id))]) { $0.blob(0) }
        }
        let read = data.flatMap { try? Self.decoder().decode(WorkspacePayload.self, from: $0) }
        let payload = read ?? WorkspacePayload()
        let now = Self.clock()
        let installed = box.state.withLock { state -> WorkspacePayload? in
            // Another reader was first: its copy is the one kept.
            if let held = state.payload { return held }
            state.payload = payload
            state.used = now
            state.lost = read == nil
            return nil
        }
        if let installed { return installed }
        let found = read != nil
        if !found { Self.lostFlag.withLock { $0 = true } }
        let (schedule, lost, later) = registry.withLock { registry -> (Bool, (@Sendable () -> Void)?, UInt64?) in
            var lost: (@Sendable () -> Void)?
            var later: UInt64?
            registry.stats.memoryRows += 1
            registry.stats.diskRows -= 1
            if !found {
                // The disk is not trusted with another payload in this run.
                registry.evicting = false
                registry.stats.lost += 1
                if registry.lostAt == 0 || now > registry.lostAt + Self.lostPause {
                    registry.lostAt = now
                    lost = registry.onLost
                } else if !registry.lostWaiting {
                    registry.lostWaiting = true
                    later = registry.lostAt + Self.lostPause - now
                }
            } else if ahead {
                registry.stats.prepared += 1
                registry.stats.preparedNanos += now - began
            } else {
                registry.stats.reads += 1
                registry.stats.readNanos += now - began
                registry.stats.slowestReadNanos = max(registry.stats.slowestReadNanos, now - began)
            }
            return (Self.wantsPass(&registry), lost, later)
        }
        lost?()
        if let later {
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(later))) { [self] in
                let told = registry.withLock { registry -> (@Sendable () -> Void)? in
                    registry.lostWaiting = false
                    registry.lostAt = Self.clock()
                    return registry.onLost
                }
                told?()
            }
        }
        if schedule { schedulePass() }
        return payload
    }

    /// Reads back, off the caller's thread, the payloads of `workspaces` that wait on disk, and
    /// counts the rest as used now: the Workspaces list names the rows of the pages around its
    /// screen, so a scroll finds them in memory.
    public func prepare(_ workspaces: some Sequence<Workspace>) {
        let now = Self.clock()
        var waiting: [WorkspacePayloadBox] = []
        for workspace in workspaces {
            let box = workspace.heavy
            guard box.id != 0 else { continue }
            let inMemory = box.state.withLock { state -> Bool in
                state.used = now
                return state.payload != nil
            }
            if !inMemory { waiting.append(box) }
        }
        guard !waiting.isEmpty else { return }
        let boxes = waiting
        ahead.async { [self] in
            for box in boxes where box.state.withLock({ $0.payload == nil }) { _ = readBack(box, ahead: true) }
        }
    }

    // MARK: Writing out

    private var databaseFile: URL { directory.appending(path: "payloads.sqlite") }

    private func open() -> SQLiteFile? {
        if let writer { return writer }
        guard !diskFailed else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        SQLiteFile.remove(at: databaseFile)
        guard let file = SQLiteFile(url: databaseFile, journal: .scratchShared),
              file.run("CREATE TABLE IF NOT EXISTS payload(id INTEGER PRIMARY KEY, data BLOB NOT NULL)") else {
            diskFailed = true
            return nil
        }
        writer = file
        // The reading connection opens with the file, so it holds the file whatever happens to its name.
        let reading = SQLiteFile(url: databaseFile, journal: .scratchShared, create: false)
        readLock.withLock { reader = reading }
        return file
    }

    /// One look at the holders (on `queue`): deletes the stored payloads nobody holds, then, with
    /// more payloads in memory than the window, writes and drops the ones used longest ago that
    /// are idle. Looks again a second later while there are still too many.
    private func pass(idle: UInt64 = WorkspacePayloads.idle) {
        let (boxes, dead, window) = registry.withLock { registry -> ([WorkspacePayloadBox], [UInt64], Int) in
            registry.passPending = false
            registry.window = Self.chosenWindow()
            let dead = registry.dead
            registry.dead = []
            // Holders are only retained here: none is released while the lock is held.
            let boxes = registry.evicting && registry.stats.memoryRows > registry.window ? registry.boxes.values.compactMap(\.box) : []
            return (boxes, dead, registry.window)
        }
        if !dead.isEmpty, let file = writer {
            let began = Self.clock()
            file.transaction {
                dead.allSatisfy { file.run("DELETE FROM payload WHERE id = ?", [.int(Int($0))]) }
            }
            note { $0.writeNanos += Self.clock() - began }
        }
        guard !boxes.isEmpty else { return measure() }
        let now = Self.clock()
        var held: [(box: WorkspacePayloadBox, used: UInt64)] = boxes.compactMap { box in
            box.state.withLock { state -> (box: WorkspacePayloadBox, used: UInt64)? in state.payload == nil ? nil : (box, state.used) }
        }
        guard held.count > window else { return measure() }
        held.sort { $0.used > $1.used }
        // A payload read after `now` was taken is in use, not idle.
        let leaving = held[window...].filter { now > $0.used && now - $0.used >= idle }
        let encoder = Self.encoder()
        var start = leaving.startIndex
        while start < leaving.endIndex, !diskFailed {
            let chunk = leaving[start..<min(start + Self.batch, leaving.endIndex)]
            start = chunk.endIndex
            var records: [(box: WorkspacePayloadBox, data: Data)] = []
            for entry in chunk {
                let state = entry.box.state.withLock { $0 }
                guard !state.stored, let payload = state.payload, let data = try? encoder.encode(payload) else { continue }
                records.append((entry.box, data))
            }
            if !records.isEmpty {
                let began = Self.clock()
                guard let file = open(), file.transaction({
                    records.allSatisfy { file.run("INSERT OR REPLACE INTO payload(id, data) VALUES(?, ?)", [.int(Int($0.box.id)), .blob($0.data)]) }
                }) else {
                    // Nothing is lost: the payloads stay in memory, as before there was a database.
                    diskFailed = true
                    registry.withLock { $0.evicting = false }
                    break
                }
                for record in records { record.box.state.withLock { $0.stored = true } }
                let took = Self.clock() - began, written = records.count
                note {
                    $0.writes += written
                    $0.writeNanos += took
                }
            }
            var dropped = 0
            for entry in chunk {
                // Read since this pass looked: it stays.
                dropped += entry.box.state.withLock { state -> Int in
                    guard state.stored, state.payload != nil, state.used == entry.used else { return 0 }
                    state.payload = nil
                    return 1
                }
            }
            let gone = dropped
            note {
                $0.memoryRows -= gone
                $0.diskRows += gone
            }
        }
        measure()
        let again = registry.withLock { Self.wantsPass(&$0) }
        if again { schedulePass() }
    }

    private func measure() {
        guard let writer else { return }
        let bytes = writer.usedBytes
        note { $0.diskBytes = bytes }
    }

    private func note(_ change: @Sendable (inout Stats) -> Void) {
        registry.withLock { change(&$0.stats) }
    }
}
