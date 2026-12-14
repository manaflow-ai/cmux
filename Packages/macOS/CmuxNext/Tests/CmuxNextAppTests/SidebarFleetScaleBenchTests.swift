import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// The sidebar pass at Leo's fleet size (cmux#67633: 583 machines in `cmux app machines`). One pass orders each
/// machine's rows once (`PersonalSidebar.order` / `mixedSections`) and draws each machine header's icon
/// (`MachineRegistry.withMachineIcons`). Each bench prints one line for the PR's table. Timings come from one
/// runner and one harness; `before` passes every session's rows to `order`, as the pass did before cmux#67633.
@MainActor @Suite(.serialized) struct SidebarFleetScaleBenchTests {
    static let machines = 583
    static let localWorkspaces = 200
    static let rowsPerMachine = 5
    static let runs = 10

    static func session(_ index: Int) -> String { index == 0 ? "s-local" : "s-\(index)" }

    static func models(_ index: Int) -> [WorkspaceModel] {
        let count = index == 0 ? localWorkspaces : rowsPerMachine
        return (0..<count).map { row in
            WorkspaceModel(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(row + 1)),
                                             key: WorkspaceKey(rawValue: "k\(row)"), name: "k\(row)"))
        }
    }

    /// Every machine's rows, interleaved by personal index so the global order is a real sort.
    static func rows() -> [PersonalWorkspace] {
        (0..<machines).flatMap { machine in
            (0..<(machine == 0 ? localWorkspaces : rowsPerMachine)).map { row in
                PersonalWorkspace(sessionID: session(machine), workspaceKey: WorkspaceKey(rawValue: "k\(row)"),
                                  index: (row * machines + machine) * 7 % 100_003)
            }
        }
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    static func time(_ body: () -> Void) -> Double {
        let clock = ContinuousClock()
        body() // warm
        let elapsed = clock.measure { for _ in 0..<runs { body() } }
        return ms(elapsed) / Double(runs)
    }

    /// `PersonalSidebar.order` once per machine: every session's rows (before) against the machine's own (after).
    @Test func orderPerMachineAtFleetScale() throws {
        let personal = PersonalStore()
        personal.workspaces = Self.rows()
        let inputs = (0..<Self.machines).map { (Self.models($0), Self.session($0)) }
        var before: [[String]] = [], after: [[String]] = []
        let beforeMs = Self.time {
            before = inputs.map { models, session in
                PersonalSidebar.order(models, rows: personal.workspaces(session: session), orderedRows: personal.workspacesInOrder).map(\.id)
            }
        }
        let afterMs = Self.time {
            after = inputs.map { models, session in
                PersonalSidebar.order(models, rows: personal.workspaces(session: session),
                                      orderedRows: personal.workspacesInOrder(session: session)).map(\.id)
            }
        }
        print("FLEET-BENCH order machines=\(Self.machines) rows=\(personal.workspaces.count) before_pass_ms=\(String(format: "%.3f", beforeMs)) after_pass_ms=\(String(format: "%.3f", afterMs))")
        #expect(before == after, "the per-session rows order each machine as every session's rows did")
    }

    /// `PersonalSidebar.mixedSections` once per machine (the `personal-mixed-order-v1` path).
    @Test func mixedSectionsPerMachineAtFleetScale() throws {
        let personal = PersonalStore()
        personal.workspaces = Self.rows()
        let inputs = (0..<Self.machines).map { (Self.models($0), Self.session($0)) }
        let passMs = Self.time {
            for (models, session) in inputs {
                _ = PersonalSidebar.mixedSections(models, groups: [], session: session, personal: personal, keepsEmptyGroups: false)
            }
        }
        print("FLEET-BENCH mixedSections machines=\(Self.machines) rows=\(personal.workspaces.count) pass_ms=\(String(format: "%.3f", passMs))")
    }

    /// The walk `mixedSections` made before it walked only its own session's rows: every machine's rows, per machine.
    static func everyRowMixedSections(_ workspaces: [WorkspaceModel], groups: [WorkspaceGroupModel], session: String,
                                      personal: PersonalStore) -> [[String]] {
        let all = personal.workspacesInOrder
        let rows = personal.workspaces(session: session)
        let ordered = personal.ordered(workspaces, session: session)
        let known = Set(groups.map(\.id))
        let byKey = Dictionary(ordered.map { (($0.key?.rawValue ?? $0.id), $0) }, uniquingKeysWith: { first, _ in first })
        let membersByGroup = Dictionary(grouping: ordered.filter { rows[($0.key?.rawValue ?? $0.id)]?.group != nil }) { rows[($0.key?.rawValue ?? $0.id)]?.group }
        let groupsAt = Dictionary(grouping: groups.filter { $0.topIndex != nil }) { $0.topIndex }
        var sections: [[String]] = [], loose: [String] = []
        func emit(_ group: WorkspaceGroupModel) {
            let members = membersByGroup[group.id] ?? []
            guard !members.isEmpty else { return }
            if !loose.isEmpty { sections.append(["-"] + loose) }
            loose = []
            sections.append([group.id.rawValue] + members.map(\.id))
        }
        for (index, row) in all.enumerated() {
            for group in groupsAt[index] ?? [] { emit(group) }
            if row.sessionID == session, let workspace = byKey[row.workspaceKey.rawValue],
               rows[(workspace.key?.rawValue ?? workspace.id)]?.group.map({ !known.contains($0) }) ?? true { loose.append(workspace.id) }
        }
        loose += ordered.filter { rows[($0.key?.rawValue ?? $0.id)] == nil }.map(\.id)
        for group in groups where group.topIndex.map({ $0 >= all.count }) ?? true { emit(group) }
        if !loose.isEmpty || sections.isEmpty { sections.append(["-"] + loose) }
        return sections
    }

    /// Grouped rows on every machine, groups placed at row positions (some shared, past the end and unplaced): the
    /// own-rows walk draws the sections the every-row walk drew, and the bench times both.
    @Test func mixedSectionsWithGroupsMatchesEveryRowWalk() throws {
        let personal = PersonalStore()
        let groupIDs = (0..<40).map { WorkspaceGroupID(rawValue: "g\($0)") }
        var rows = Self.rows()
        for index in rows.indices where index % 3 == 0 { rows[index].group = groupIDs[index % groupIDs.count] }
        personal.workspaces = rows
        let count = rows.count
        let groups = groupIDs.enumerated().map { offset, id in
            WorkspaceGroupModel(WorkspaceGroupSnapshot(id: id, name: id.rawValue, index: offset,
                                                       topIndex: offset % 7 == 0 ? nil : offset % 11 == 0 ? count + 5 : (offset * 977) % count))
        }
        let inputs = (0..<Self.machines).map { (Self.models($0), Self.session($0)) }
        var before: [[[String]]] = [], after: [[[String]]] = []
        let beforeMs = Self.time {
            before = inputs.map { Self.everyRowMixedSections($0.0, groups: groups, session: $0.1, personal: personal) }
        }
        let afterMs = Self.time {
            after = inputs.map { models, session in
                PersonalSidebar.mixedSections(models, groups: groups, session: session, personal: personal, keepsEmptyGroups: false)
                    .map { [$0.group?.id.rawValue ?? "-"] + $0.workspaces.map(\.id) }
            }
        }
        print("FLEET-BENCH mixedSections-groups machines=\(Self.machines) rows=\(count) groups=\(groups.count) before_pass_ms=\(String(format: "%.3f", beforeMs)) after_pass_ms=\(String(format: "%.3f", afterMs))")
        #expect(before == after, "the own-rows walk draws the sections every machine's rows drew")
    }

    /// `MachineRegistry.withMachineIcons` over one header per machine, each a Cloud record in the home registry.
    @Test func withMachineIconsAtFleetScale() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let records = (0..<Self.machines).map { index in
            SessionRecord(id: Self.session(index), machineName: "Machine \(index)", sessionName: Self.session(index),
                          transport: index == 0 ? .object(["kind": .string("local")]) : .object(["kind": .string("cloud"), "machine": .string("m\(index)")]),
                          lastSeenMs: 1_000, capabilities: ["profiles-v1"], migrated: true, icon: index % 3 == 0 ? "🚀" : nil)
        }
        store.applyPersonal(PersonalState(revision: 1, sessions: records, workspaces: Self.rows()))
        let sections = (0..<Self.machines).map { index in
            SidebarRowSection(kind: .machine(index == 0 ? SidebarMachine(id: .local, name: "This Mac", kind: .local)
                                                        : SidebarMachine(id: MachineID("m\(index)"), name: "Machine \(index)", kind: .cloud)),
                              nodes: [])
        }
        var drawn: [SidebarRowSection] = []
        let passMs = Self.time { drawn = services.machines.withMachineIcons(sections) }
        print("FLEET-BENCH withMachineIcons machines=\(Self.machines) pass_ms=\(String(format: "%.3f", passMs)) index_builds=\(store.personal.sessionIDsByKeyBuilds)")
        #expect(drawn.count == Self.machines)
        #expect(store.personal.sessionIDsByKeyBuilds == 1, "the machine-id index is built once, not per header or per pass")
    }

    /// The stable-sort `PersonalStore.workspaces.didSet` ran before enumerated sorting: built an `orderKey` string
    /// dictionary and allocated two keys per equal-index comparison, plus a second pass to group by session.
    private static func legacyOrderAndGroup(_ workspaces: [PersonalWorkspace]) -> ([PersonalWorkspace], [String: [PersonalWorkspace]], [String: [Int]]) {
        func key(_ row: PersonalWorkspace) -> String { row.sessionID + "\u{0}" + row.workspaceKey.rawValue }
        let offsets = Dictionary(workspaces.enumerated().map { (key($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
        let ordered = workspaces.sorted {
            $0.index == $1.index ? (offsets[key($0)] ?? .max) < (offsets[key($1)] ?? .max) : $0.index < $1.index
        }
        let bySession = Dictionary(grouping: ordered, by: \.sessionID)
        var positions: [String: [Int]] = [:]
        for (position, row) in ordered.enumerated() { positions[row.sessionID, default: []].append(position) }
        return (ordered, bySession, positions)
    }

    /// `PersonalStore.workspaces` set and `PersonalStore.group(_:)` lookup at fleet scale (583 machines / 3,110 rows):
    /// enumerated stable sort eliminates O(N log N) string-key allocations and dictionary lookups during tie-breaks,
    /// and `groupIndex` turns O(G) linear scans into O(1) dictionary lookups.
    @Test func personalWorkspacesSetAndGroupLookupAtFleetScale() throws {
        let distinctRows = Self.rows()
        // Realistic default case: many un-dragged rows share index buckets (ties trigger comparator tie-breaker).
        let tiedRows = distinctRows.enumerated().map { offset, row in
            PersonalWorkspace(sessionID: row.sessionID, workspaceKey: row.workspaceKey, index: offset % 5)
        }
        let personal = PersonalStore()
        var legacyDistinct: [PersonalWorkspace] = [], legacyTied: [PersonalWorkspace] = []
        let distinctBeforeMs = Self.time { legacyDistinct = Self.legacyOrderAndGroup(distinctRows).0 }
        let distinctAfterMs = Self.time { personal.workspaces = distinctRows }
        #expect(personal.workspacesInOrder == legacyDistinct, "enumerated sort preserves exact order for distinct indices")

        let tiedBeforeMs = Self.time { legacyTied = Self.legacyOrderAndGroup(tiedRows).0 }
        let tiedAfterMs = Self.time { personal.workspaces = tiedRows }
        #expect(personal.workspacesInOrder == legacyTied, "enumerated sort preserves daemon input order on equal indices")
        print("FLEET-BENCH personalWorkspaces-set rows=\(distinctRows.count) distinct_before_ms=\(String(format: "%.3f", distinctBeforeMs)) distinct_after_ms=\(String(format: "%.3f", distinctAfterMs)) tied_before_ms=\(String(format: "%.3f", tiedBeforeMs)) tied_after_ms=\(String(format: "%.3f", tiedAfterMs))")

        let groupIDs = (0..<40).map { WorkspaceGroupID(rawValue: "g\($0)") }
        let groups = groupIDs.enumerated().map { offset, id in
            WorkspaceGroupModel(WorkspaceGroupSnapshot(id: id, name: id.rawValue, index: offset))
        }
        personal.groups = groups
        var linearHits = 0, indexedHits = 0
        let groupBeforeMs = Self.time {
            linearHits = 0
            for _ in 0..<Self.machines {
                for id in groupIDs where groups.first(where: { $0.id == id }) != nil { linearHits += 1 }
            }
        }
        let groupAfterMs = Self.time {
            indexedHits = 0
            for _ in 0..<Self.machines {
                for id in groupIDs where personal.group(id) != nil { indexedHits += 1 }
            }
        }
        #expect(indexedHits == linearHits && indexedHits == Self.machines * groupIDs.count)
        #expect(personal.group(WorkspaceGroupID(rawValue: "missing")) == nil)
        print("FLEET-BENCH personalGroup-lookup groups=\(groupIDs.count) lookups=\(indexedHits) before_ms=\(String(format: "%.3f", groupBeforeMs)) after_ms=\(String(format: "%.3f", groupAfterMs))")
    }
}
