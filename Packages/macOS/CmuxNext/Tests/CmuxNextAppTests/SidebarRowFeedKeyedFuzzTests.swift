import CmuxNextCompat
import CmuxNextSidebar
import Foundation
import Observation
import Testing

/// One window over fake workspaces in spaces, for the keyed row feed (`SidebarRowFeed.hears`): each workspace has a
/// value its row shows and whether it lists, every row shows one shared value, and the window shows one space at a
/// time. The world is the writer: it writes a value and names the workspace through its own `WorkspaceRowChanges`,
/// as a store does. It also keeps what the feed must do for those names, by the feed's rules alone:
///
/// - a named workspace whose row the window lists maps once in the next frame, however often it was named;
/// - a named workspace whose row is parked (its space is hidden, or it does not list) maps once when a pass lists it;
/// - a workspace no pass listed before maps once in the pass that lists it; a known row nobody named maps never.
///
/// `expectedMaps` counts those, `maps` counts what the feed ran, and `stale()` compares every row the window shows
/// with a fresh map of its workspace. The pass runs under an observation, as the app's does, so a listing that
/// flips wakes it through the feed's flip counter.
@MainActor final class SidebarKeyedWorld {
    @Observable final class Cell {
        var value = 0
        var lists = true
    }

    @Observable final class Shared {
        var value = 0
    }

    final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    let frames = Frames()
    let shared = Shared()
    let changes = WorkspaceRowChanges()
    let spaces: [[WorkspaceID]]
    private var cells: [WorkspaceID: Cell] = [:]
    /// The workspaces the window holds (`keeps`): all but the closed ones.
    private(set) var held: Set<WorkspaceID>
    private(set) var space = 0
    private(set) var feed: SidebarRowFeed!

    /// Row maps and listing rule runs the feed made, structural passes, and the passes an observation woke.
    private(set) var maps = 0, rules = 0, passes = 0, wakes = 0
    /// What the window shows: the last pass's rows in order, patched by the feed since.
    private(set) var order: [WorkspaceID] = []
    private(set) var rows: [WorkspaceID: SidebarWorkspace] = [:]
    /// Patches for a row the window does not list.
    private(set) var strayPatches = 0
    private(set) var missed: [WorkspaceID] = []
    private var needsPass = false

    /// The rows the feed holds by the model: mapped and current, or named since their last map.
    private enum Known { case current, marked }
    private var known: [WorkspaceID: Known] = [:]
    private var listed: Set<WorkspaceID> = []
    /// Listed rows named since the last frame: each maps once in the next.
    private var queued: Set<WorkspaceID> = []
    /// Row maps the feed owes by the model, in all and by a frame's flush alone.
    private(set) var expectedMaps = 0, expectedFlushMaps = 0

    /// `audits` nil: the feed hears no changes (each row observes its reads, as before rows were keyed).
    init(spaces count: Int, each: Int, audits: Bool?) {
        spaces = (0..<count).map { space in (0..<each).map { WorkspaceID("s\(space)w\($0)") } }
        held = Set(spaces.joined())
        for id in held { cells[id] = Cell() }
        let frames = frames
        feed = SidebarRowFeed(schedule: { frames.work.append($0) }, keeps: { [unowned self] in self.held.contains($0) })
        feed.onChange = { [unowned self] patches in
            for row in patches {
                if self.rows[row.id] == nil { self.strayPatches += 1 } else { self.rows[row.id] = row }
            }
        }
        if let audits { feed.hears(changes, audits: audits, onMiss: { [unowned self] in self.missed.append($0) }) }
        pass()
    }

    func cell(_ id: WorkspaceID) -> Cell {
        guard let cell = cells[id] else { preconditionFailure("no workspace \(id.rawValue)") }
        return cell
    }

    /// The row of `id` mapped now.
    func fresh(_ id: WorkspaceID) -> SidebarWorkspace {
        SidebarWorkspace(id: id, machineID: .local, title: "\(cell(id).value)|\(shared.value)")
    }

    // MARK: Writers

    /// Names `ids` in one report, as the store that wrote them does.
    func name(_ ids: [WorkspaceID]) {
        for id in ids where known[id] != nil {
            if listed.contains(id) { queue(id) } else { known[id] = .marked }
        }
        changes.changed(ids.map(\.rawValue))
    }

    /// Says every row changed.
    func nameAll() {
        for id in known.keys {
            if listed.contains(id) { queue(id) } else { known[id] = .marked }
        }
        changes.changedAll("SidebarKeyedWorld.shared")
    }

    private func queue(_ id: WorkspaceID) {
        guard queued.insert(id).inserted else { return }
        expectedMaps += 1
        expectedFlushMaps += 1
    }

    /// The window shows another space (a structural change: the pass runs).
    func show(_ space: Int) {
        self.space = space
        pass()
    }

    /// Workspace `id` closes (a structural change: the pass runs).
    func close(_ id: WorkspaceID) {
        held.remove(id)
        known[id] = nil
        pass()
    }

    // MARK: The window

    /// The structural pass and its fill, under the observation that wakes the next one.
    func pass() {
        passes += 1
        needsPass = false
        let ids = spaces[space].filter { held.contains($0) }
        let named: [SidebarWorkspace] = withObservationTracking {
            feed.beginPass(inputs: 0)
            let lists = ids.filter { id in
                feed.lists(id) { [unowned self] in
                    self.rules += 1
                    return self.cell(id).lists
                }
            }
            return lists.map { id in
                feed.row(id, machine: .local) { [unowned self] in
                    self.maps += 1
                    return self.fresh(id)
                }
            }
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.needsPass else { return }
                (self.needsPass, self.wakes) = (true, self.wakes + 1)
            }
        }
        let filled = feed.fill([SidebarSection(kind: .machine(Self.machine), nodes: named.map { .workspace($0) })]).flatMap(\.workspaces)
        order = filled.map(\.id)
        rows = Dictionary(uniqueKeysWithValues: filled.map { ($0.id, $0) })
        let now = Set(order)
        for id in now {
            if known[id] != .current { expectedMaps += 1 }
            known[id] = .current
        }
        listed = now
    }

    /// ONE display frame: the work the feed scheduled before it. Returns how many pieces of work ran.
    @discardableResult func frame() -> Int {
        let work = frames.work
        frames.work.removeAll()
        for item in work { item() }
        queued.removeAll()
        return work.count
    }

    /// Frames, and the passes they wake, until nothing is scheduled; false when it did not end.
    @discardableResult func quiesce() -> Bool {
        for _ in 0..<50 {
            frame()
            if needsPass { pass() }
            if frames.work.isEmpty, !needsPass { return true }
        }
        return false
    }

    var pending: Int { frames.work.count }

    /// What the window shows that a fresh pass over the stores would not: an order that differs, then each row
    /// that differs from a fresh map of its workspace.
    func stale() -> [String] {
        let expected = spaces[space].filter { held.contains($0) && cell($0).lists }
        var wrong: [String] = []
        if order != expected { wrong.append("lists \(order.count) rows, the stores list \(expected.count)") }
        for id in expected where rows[id] != fresh(id) {
            wrong.append("\(id.rawValue) shows \(rows[id]?.title ?? "nothing"), is \(fresh(id).title)")
        }
        return wrong
    }
}

/// Random sequences of every kind of write a row hears of, at 2,000 workspaces in four spaces, each write named by
/// its writer: after every one the window shows exactly what a fresh pass would (no stale row, no missing or extra
/// row), and the feed mapped exactly the rows that were named (all the listed ones on a shared write). Run audited
/// first (the rows and listings also observe their reads): no write may be a miss, and no row may map because only
/// an observation woke it. Then the same sequence not audited, as a release build runs: the same rows and the same
/// counts with no observation at all. A failure prints its seed and step; `SIDEBAR_KEYED_FUZZ_SEED` and
/// `SIDEBAR_KEYED_FUZZ_STEPS` run another sequence.
@MainActor @Suite struct SidebarRowFeedKeyedFuzzTests {
    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    nonisolated static let seeds: [UInt64] =
        [1, 0xC0FFEE, 2_026_1207] + (ProcessInfo.processInfo.environment["SIDEBAR_KEYED_FUZZ_SEED"].flatMap { UInt64($0) }.map { [$0] } ?? [])

    nonisolated static let steps = ProcessInfo.processInfo.environment["SIDEBAR_KEYED_FUZZ_STEPS"].flatMap { Int($0) } ?? 400

    /// One random write, named by its writer; returns what it did, for a failure's message.
    static func mutate(_ world: SidebarKeyedWorld, _ random: inout Random) -> String {
        let live = world.spaces.joined().filter { world.held.contains($0) }
        func pick() -> WorkspaceID { live[Int.random(in: 0..<live.count, using: &random)] }
        func write(_ id: WorkspaceID) { world.cell(id).value = Int.random(in: 0..<1_000_000, using: &random) }
        switch Int.random(in: 0..<100, using: &random) {
        case 0..<30:
            let id = pick()
            write(id)
            world.name([id])
            return "one \(id.rawValue)"
        case 30..<45:
            // Several workspaces, some twice, in one apply or as one report each.
            let ids = (0..<Int.random(in: 2...24, using: &random)).map { _ in pick() }
            if Bool.random(using: &random) {
                world.changes.batch {
                    for id in ids {
                        write(id)
                        world.name([id])
                    }
                }
            } else {
                ids.forEach(write)
                world.name(ids)
            }
            return "several \(ids.count)"
        case 45..<52:
            world.shared.value += 1
            world.nameAll()
            return "shared"
        case 52..<67:
            let id = pick()
            world.cell(id).lists.toggle()
            world.name([id])
            return "lists \(id.rawValue) \(world.cell(id).lists)"
        case 67..<77:
            let space = Int.random(in: 0..<world.spaces.count, using: &random)
            world.show(space)
            return "show \(space)"
        case 77..<82:
            let id = pick()
            world.close(id)
            return "close \(id.rawValue)"
        case 82..<90:
            // A name with no write behind it, and one no workspace has.
            let id = pick()
            world.name([id, WorkspaceID("nobody")])
            return "name only \(id.rawValue)"
        default:
            // A write and its name in two reports, the name first: both before the frame.
            let id = pick()
            world.name([id])
            write(id)
            world.name([id])
            return "name first \(id.rawValue)"
        }
    }

    @Test(arguments: SidebarRowFeedKeyedFuzzTests.seeds) func everyNamedWriteShowsAndMapsExactlyItsRows(seed: UInt64) {
        for audits in [true, false] {
            let world = SidebarKeyedWorld(spaces: 4, each: 500, audits: audits), mode = audits ? "audited" : "keyed"
            var random = Random(state: seed), trail: [String] = []
            #expect(world.quiesce())
            #expect(world.maps == 500 && world.expectedMaps == 500, "seed \(seed) \(mode): the first pass mapped \(world.maps) rows")
            for step in 0..<Self.steps {
                trail.append(Self.mutate(world, &random))
                let ended = world.quiesce(), stale = world.stale(), what = "seed \(seed) \(mode) step \(step) (\(trail.suffix(4).joined(separator: "; ")))"
                guard ended, stale.isEmpty, world.maps == world.expectedMaps, world.feed.keyMisses.isEmpty, world.strayPatches == 0 else {
                    #expect(ended, "\(what): the window did not come to rest")
                    #expect(stale.isEmpty, "\(what): STALE \(stale.prefix(5))")
                    #expect(world.maps == world.expectedMaps, "\(what): mapped \(world.maps) rows for \(world.expectedMaps) named")
                    #expect(world.feed.keyMisses.isEmpty, "\(what): misses \(world.feed.keyMisses.keys.map(\.rawValue).sorted())")
                    #expect(world.strayPatches == 0, "\(what): \(world.strayPatches) patches for rows the window does not list")
                    return
                }
            }
            // By a flush, only names mapped rows: audited, no row mapped because an observation alone woke it.
            #expect(world.feed.mapsNamed == world.expectedFlushMaps && world.feed.mapsHeard == 0,
                    "seed \(seed) \(mode): flushes mapped \(world.feed.mapsNamed) named and \(world.feed.mapsHeard) heard rows for \(world.expectedFlushMaps) named")
            #expect(world.missed.isEmpty)
            print("SIDEBAR-KEYED-FUZZ seed \(seed) \(mode): \(Self.steps) steps, \(world.maps) maps, \(world.rules) rule runs, \(world.passes) passes")
        }
    }

    /// The audit has teeth: in the same world one write that no writer names is counted as a miss of its row, and
    /// one listing flipped with no name as a miss of its workspace. Not audited, the same writes leave the window
    /// stale, which is what the oracle of the test above reports.
    @Test(arguments: SidebarRowFeedKeyedFuzzTests.seeds) func anUnnamedWriteIsCaughtAsAMiss(seed: UInt64) {
        var random = Random(state: seed)
        let audited = SidebarKeyedWorld(spaces: 4, each: 500, audits: true), keyed = SidebarKeyedWorld(spaces: 4, each: 500, audits: false)
        for _ in 0..<50 {
            var copy = random
            _ = Self.mutate(audited, &random)
            _ = Self.mutate(keyed, &copy)
            audited.quiesce()
            keyed.quiesce()
        }
        #expect(audited.feed.keyMisses.isEmpty && audited.stale().isEmpty && keyed.stale().isEmpty, "seed \(seed): the named writes left a miss or a stale row")
        let shown = audited.order
        let row = shown[Int.random(in: 0..<shown.count, using: &random)], listing = shown.first { $0 != row } ?? row
        for world in [audited, keyed] {
            world.cell(row).value = -1
            world.cell(listing).lists = false
            world.quiesce()
        }
        #expect(audited.feed.keyMisses == [row: 1, listing: 1], "seed \(seed): misses \(audited.feed.keyMisses.map { "\($0.key.rawValue)=\($0.value)" }.sorted())")
        #expect(Set(audited.missed) == [row, listing] && audited.changes.misses == 2)
        #expect(audited.stale().isEmpty, "seed \(seed): the audited window shows the unnamed writes late: \(audited.stale())")
        #expect(keyed.stale().count == 2 && keyed.feed.keyMisses.isEmpty, "seed \(seed): not audited, the unnamed writes show as \(keyed.stale())")
    }
}
