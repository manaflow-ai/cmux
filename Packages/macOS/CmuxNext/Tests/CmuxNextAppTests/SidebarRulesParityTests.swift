@testable import CmuxNextSidebar
import Testing

/// Parity of the `sidebar_rules` op (cmux-layout-reducer sidebar_rules.rs) with the Swift it replaced: each test
/// runs a test-only copy of the old Swift rule and the Rust-backed type on the same generated inputs, step by step.
@MainActor
struct SidebarRulesParityTests {
    /// A fixed-seed generator, so a failure replays.
    struct Draw {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        mutating func flip() -> Bool { next(2) == 0 }
    }

    static let ids = ["a", "b", "c", "d", "e"]
    static let groups = ["g1", "g2", "g3"]
    static let statuses: [SidebarMachine.Status] = [
        .connected, .connecting, .reconnecting, .offline, .updateAvailable, .updateRequired, .installRequired,
        .installing, .authFailed, .unreachable, .failed, .disconnected, .paused, .pausedIdle, .pausing, .resuming, .deleting,
    ]

    static func row(_ id: String, on machine: MachineID = .local) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(id), machineID: machine, title: id)
    }

    // MARK: join hold

    @Test func joinHoldMatchesTheOldSwift() {
        for seed in 1...40 {
            var draw = Draw(state: UInt64(seed))
            var old = OldJoinHold()
            var new = GroupJoinHold()
            for step in 0..<40 {
                let id = Self.ids[draw.next(Self.ids.count)]
                switch draw.next(4) {
                case 0:
                    let group = Self.groups[draw.next(Self.groups.count)]
                    old.hold(id, group: group)
                    new.hold(id, group: group)
                case 1:
                    #expect(old.claim(id) == new.claim(id), "seed \(seed) step \(step): claim \(id)")
                case 2:
                    old.release(id)
                    new.release(id)
                default:
                    let sections = Self.joinSections(&draw)
                    let catchingUp = draw.flip()
                    let want = old.pass(over: sections, catchingUp: catchingUp)
                    let got = new.pass(over: sections, catchingUp: catchingUp)
                    #expect(want.hidden == got.hidden, "seed \(seed) step \(step): hidden")
                    #expect(want.due.map { "\($0.id)>\($0.group)" } == got.due.map { "\($0.id)>\($0.group)" },
                            "seed \(seed) step \(step): due")
                }
                #expect(old.isEmpty == new.isEmpty)
                for id in Self.ids { #expect(old.holds(id) == new.holds(id), "seed \(seed) step \(step): holds \(id)") }
            }
        }
    }

    static func joinSections(_ draw: inout Draw) -> [SidebarSection] {
        (0..<(1 + draw.next(2))).map { _ in
            let nodes: [SidebarNode] = Self.ids.compactMap { id in
                switch draw.next(4) {
                case 0: return .workspace(row(id))
                case 1: return .group(SidebarGroup(id: GroupID(Self.groups[draw.next(Self.groups.count)]), name: "g", workspaces: [row(id)]))
                default: return nil
                }
            }
            return SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: nodes)
        }
    }

    // MARK: connection labels

    @Test func connectionLabelsMatchTheOldSwift() {
        for quiet in [false, true] {
            let grace = SidebarPlaceholderGrace(wait: .seconds(3600))
            grace.quietConnectOverride = quiet
            let sections = Self.statuses.map { status in
                SidebarSection(kind: .machine(SidebarMachine(id: MachineID("m-\(status.rawValue)"), name: "m", kind: .ssh, status: status)), nodes: [])
            } + [SidebarSection(kind: .pinned, nodes: [])]
            let held = grace.holdingConnectingLabels(sections)
            for (section, shown) in zip(sections, held) {
                guard let machine = section.machine else { #expect(shown.machine == nil); continue }
                // A first look never ended a wait: the old rule held every status that heals on its own.
                let want = OldLabels.healsOnItsOwn(machine.status, quietResume: quiet)
                #expect(shown.machine?.holdsStatusLabel == want, "\(machine.status) quiet \(quiet)")
            }
        }
    }

    // MARK: seed

    @Test func seedMergeMatchesTheOldSwift() async {
        let machines = [
            SidebarMachine(id: .local, name: "This Mac", kind: .local),
            SidebarMachine(id: MachineID("cloud"), name: "cloud", kind: .cloud),
            SidebarMachine(id: MachineID("ssh"), name: "ssh", kind: .ssh),
        ]
        for seed in 1...30 {
            var draw = Draw(state: UInt64(seed) &* 7919)
            let saved = Self.seedSections(&draw, machines: machines, rows: true)
            var old = OldSeed(sections: saved, grace: SidebarPlaceholderGrace(clock: ParityClock()))
            var new = SidebarSeed(sections: saved, grace: SidebarPlaceholderGrace(clock: ParityClock()))
            var launching = true
            for step in 0..<12 {
                if draw.next(4) == 0 { launching = false }
                let live = Self.seedSections(&draw, machines: machines, rows: false)
                let failed = Set(machines.map(\.id).filter { _ in draw.next(5) == 0 })
                let unloaded = Set(machines.map(\.id).filter { _ in draw.next(3) == 0 })
                let want = old.merge(live, launching: launching, failed: failed, unloaded: unloaded)
                let got = new.merge(live, launching: launching, failed: failed, unloaded: unloaded)
                #expect(Self.shape(want) == Self.shape(got), "seed \(seed) step \(step)")
                #expect(Self.shape(old.sections) == Self.shape(new.sections), "seed \(seed) step \(step): saved")
                if draw.flip() { for _ in 0..<4 { await Task.yield() } }
            }
        }
    }

    static func seedSections(_ draw: inout Draw, machines: [SidebarMachine], rows: Bool) -> [SidebarSection] {
        var sections: [SidebarSection] = draw.flip() ? [SidebarSection(kind: .pinned, nodes: rows ? [.workspace(row("pin"))] : [])] : []
        for var machine in machines where draw.next(4) != 0 {
            machine.status = Self.statuses[draw.next(Self.statuses.count)]
            let count = rows || draw.next(3) == 0 ? draw.next(3) : 0
            sections.append(SidebarSection(kind: .machine(machine), nodes: (0..<count).map { .workspace(row("\(machine.id.rawValue)-\($0)", on: machine.id)) }))
        }
        return sections
    }

    /// Each section's id and the rows it draws.
    static func shape(_ sections: [SidebarSection]) -> [String] {
        sections.map { "\(RustSidebarRules.key($0.id)): " + $0.workspaces.map(\.id.rawValue).joined(separator: ",") }
    }

    // MARK: folds

    @Test func foldsMatchTheOldSwift() {
        for seed in 1...40 {
            var draw = Draw(state: UInt64(seed) &* 104_729)
            var old = OldFolds()
            var folds = RustSidebarRules.Folds()
            var serials: [String: [Int]] = [:]
            func rule(_ name: String, _ group: String? = nil, _ edit: (inout RustSidebarRules.Request) -> Void = { _ in }) -> RustSidebarRules.Reply? {
                var request = RustSidebarRules.Request(name)
                (request.folds, request.group) = (folds, group)
                edit(&request)
                let reply = RustSidebarRules.call(request)
                if let next = reply?.folds { folds = next }
                return reply
            }
            for step in 0..<40 {
                let group = Self.groups[draw.next(Self.groups.count)]
                let collapsed = draw.flip()
                switch draw.next(6) {
                case 0:
                    let untilShown = draw.flip()
                    let want = old.add(group, collapsed: collapsed, untilShown: untilShown)
                    let got = rule("fold_add", group) { ($0.collapsed, $0.until_shown) = (collapsed, untilShown) }?.serial
                    #expect(want == got, "seed \(seed) step \(step): serial")
                    serials[group, default: []].append(want)
                case 1:
                    let known = serials[group] ?? [0]
                    let serial = known[draw.next(known.count)]
                    old.settle(group, serial: serial)
                    _ = rule("fold_settle", group) { $0.serial = serial }
                case 2:
                    #expect(old.holds(group, collapsed: collapsed) == rule("fold_holds", group) { $0.collapsed = collapsed }?.holds)
                case 3:
                    #expect(old.drop(group) == rule("fold_drop", group)?.dropped)
                case 4:
                    let shown = Dictionary(uniqueKeysWithValues: Self.groups.filter { _ in draw.flip() }.map { ($0, draw.flip()) })
                    let got = (rule("fold_apply") { $0.shown = shown }?.writes ?? []).compactMap { write -> String? in
                        if case let .pair(pair) = write { return "\(pair.group)=\(pair.collapsed)" }
                        return nil
                    }
                    #expect(old.apply(shown).sorted() == got.sorted(), "seed \(seed) step \(step): apply")
                default:
                    let last = Self.groups.filter { _ in draw.flip() }.map { ($0, draw.flip()) }
                    let got = (rule("fold_echo") { $0.last = last.map { RustSidebarRules.GroupFold($0.0, $0.1) } }?.writes ?? []).compactMap { write -> String? in
                        if case let .echo(echo) = write { return "\(echo.group)=\(echo.collapsed) model \(echo.set_model) confirmed \(echo.confirmed)" }
                        return nil
                    }
                    #expect(old.echo(last) == got, "seed \(seed) step \(step): echo")
                }
                #expect(old.folds.mapValues { "\($0.collapsed) \($0.serial) \($0.untilShown)" }
                        == folds.folds.mapValues { "\($0.collapsed) \($0.serial) \($0.until_shown)" }, "seed \(seed) step \(step)")
            }
        }
    }
}

// MARK: the Swift these rules replaced (test-only copies)

/// `GroupJoinHold` before it called `join_pass` / `join_claim`.
private struct OldJoinHold {
    struct Entry { var group: String; var joined = false }
    var held: [String: Entry] = [:]
    var isEmpty: Bool { held.isEmpty }
    func holds(_ id: String) -> Bool { held[id] != nil }
    mutating func hold(_ id: String, group: String) { held[id] = Entry(group: group) }
    mutating func release(_ id: String) { held[id] = nil }
    mutating func claim(_ id: String) -> Bool {
        guard var entry = held[id] else { return true }
        if entry.joined { return false }
        entry.joined = true
        held[id] = entry
        return true
    }
    mutating func pass(over sections: [SidebarSection], catchingUp: Bool) -> (hidden: Set<String>, due: [(id: String, group: String)]) {
        guard !held.isEmpty else { return ([], []) }
        var hidden: Set<String> = []
        var due: [(id: String, group: String)] = []
        for section in sections {
            for node in section.nodes {
                switch node {
                case let .workspace(workspace):
                    let id = workspace.id.rawValue
                    guard let entry = held[id] else { continue }
                    if !entry.joined {
                        hidden.insert(id)
                        due.append((id, entry.group))
                    } else if catchingUp {
                        hidden.insert(id)
                    } else {
                        held[id] = nil
                    }
                case let .group(group):
                    for workspace in group.workspaces { held[workspace.id.rawValue] = nil }
                case .item:
                    continue
                }
            }
        }
        return (hidden, due)
    }
}

/// `SidebarPlaceholderGrace.healsOnItsOwn` before `label_plan`.
private enum OldLabels {
    static func healsOnItsOwn(_ status: SidebarMachine.Status, quietResume: Bool) -> Bool {
        switch status {
        case .connecting, .reconnecting, .unreachable, .offline: true
        case .resuming: quietResume
        case .connected, .updateAvailable, .updateRequired, .installRequired, .installing, .authFailed, .failed,
             .disconnected, .paused, .pausedIdle, .pausing, .deleting: false
        }
    }
}

/// `SidebarSeed.merge` before `seed_merge`.
@MainActor
private struct OldSeed {
    var sections: [SidebarSection]
    var settled = false
    var suppressedSections: Set<SectionID> = []
    let grace: SidebarPlaceholderGrace

    static func isLoading(_ section: SidebarSection, launching: Bool) -> Bool {
        guard let machine = section.machine else { return launching }
        return machine.kind == .local ? launching : machine.status == .connecting
    }

    mutating func merge(_ live: [SidebarSection], launching: Bool, failed: Set<MachineID>, unloaded: Set<MachineID>) -> [SidebarSection] {
        if !launching, !settled {
            settled = true
            grace.keep([])
        }
        var result: [SidebarSection] = []
        for section in live {
            let machineFailed = section.machine.map { failed.contains($0.id) || $0.status.needsAttention } ?? false
            let loading = Self.isLoading(section, launching: launching)
                || (!machineFailed && section.machine.map { unloaded.contains($0.id) } == true)
            if machineFailed {
                suppressedSections.insert(section.id)
                grace.reset(section.id)
            }
            if !loading {
                sections.removeAll { $0.id == section.id }
                grace.reset(section.id)
            }
            guard loading, section.workspaces.isEmpty else {
                result.append(section)
                continue
            }
            var filled = section
            if let saved = sections.first(where: { $0.id == section.id }) {
                filled.nodes = saved.nodes
            } else if let machine = section.machine, machine.kind != .local, launching, !settled, !machineFailed,
                      !suppressedSections.contains(section.id) {
                if grace.allows(section.id) { filled.nodes = SidebarSeed.placeholders(machine: machine.id).map(SidebarNode.workspace) }
            }
            result.append(filled)
        }
        let listed = Set(live.map(\.id))
        if launching {
            for (index, saved) in sections.enumerated() where !listed.contains(saved.id) {
                result.insert(saved, at: min(index, result.count))
            }
        } else {
            sections.removeAll { !listed.contains($0.id) }
            grace.keep(listed)
        }
        return result
    }
}

/// `SidebarRowEdits`' pending folds before the `fold_*` rules (over group ids and shown folds).
private struct OldFolds {
    struct Fold { var collapsed: Bool; var serial: Int; var untilShown = false }
    var folds: [String: Fold] = [:]
    var serial = 0
    mutating func add(_ group: String, collapsed: Bool, untilShown: Bool) -> Int {
        serial += 1
        folds[group] = Fold(collapsed: collapsed, serial: serial, untilShown: untilShown)
        return serial
    }
    mutating func settle(_ group: String, serial: Int) { if folds[group]?.serial == serial { folds[group] = nil } }
    func holds(_ group: String, collapsed: Bool) -> Bool { folds[group]?.collapsed == collapsed }
    mutating func drop(_ group: String) -> Bool { folds.removeValue(forKey: group) != nil }
    mutating func apply(_ shown: [String: Bool]) -> [String] {
        var writes: [String] = []
        for (group, fold) in folds {
            guard let isCollapsed = shown[group] else { continue }
            guard isCollapsed != fold.collapsed else {
                if fold.untilShown { folds[group] = nil }
                continue
            }
            writes.append("\(group)=\(fold.collapsed)")
        }
        return writes
    }
    mutating func echo(_ last: [(String, Bool)]) -> [String] {
        var writes: [String] = []
        for (group, collapsed) in last {
            if let held = folds[group] {
                if held.untilShown { // an echo under a held document fold is its confirmed fold (not drawn); a matching one ends the hold
                    if held.collapsed == collapsed { folds[group] = nil }
                    writes.append("\(group)=\(collapsed) model false confirmed true")
                }
                continue
            }
            writes.append("\(group)=\(collapsed) model true confirmed true")
        }
        return writes
    }
}

/// A clock whose sleeps complete on the next task turn.
private struct ParityClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration = .zero
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    var now: Instant { Instant() }
    var minimumResolution: Duration { .nanoseconds(1) }
    func sleep(until _: Instant, tolerance _: Duration?) async throws {}
}
