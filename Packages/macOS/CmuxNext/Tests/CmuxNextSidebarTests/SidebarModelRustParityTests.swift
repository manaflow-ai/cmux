import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Parity: the Swift `SidebarModel` rules as they were before they called Rust (copied below, test-only) against the
/// `sidebar_model` op, on the same generated inputs. Any difference is a behavior change.
@MainActor @Suite struct SidebarModelRustParityTests {
    // MARK: The Swift rules as they were (SidebarModel.swift before step B)

    private func oldOrderedSelection(_ selection: Set<WorkspaceID>, listed: [WorkspaceID], drawn: [WorkspaceID]) -> [WorkspaceID] {
        guard listed.count < selection.count else { return listed }
        let tiles = selection.subtracting(listed)
        return drawn.filter(tiles.contains) + listed
    }

    private func oldDropClosed(_ selection: Set<WorkspaceID>, active: WorkspaceID?, closed: Set<WorkspaceID>,
                               successor: WorkspaceID?) -> (Set<WorkspaceID>, WorkspaceID?) {
        var selection = selection.subtracting(closed), active = active
        if let shown = active, closed.contains(shown) { active = successor; selection = successor.map { [$0] } ?? [] }
        return (selection, active)
    }

    private func oldListMachines(_ listed: [SidebarMachine], groupsByComputer: Bool, showsLocalMachine: Bool)
        -> (labels: [MachineID: String], cloud: Set<MachineID>, machines: [MachineID: SidebarMachine]) {
        var labels: [MachineID: String] = [:], machines: [MachineID: SidebarMachine] = [:]
        if !groupsByComputer {
            for machine in listed {
                guard machine.kind != .local, !machine.holdsStatusLabel, let status = Strings.attentionStatus(machine.status) else { continue }
                labels[machine.id] = status
            }
        }
        let cloud = Set(listed.filter { $0.kind == .cloud }.map(\.id))
        if Set(listed.map(\.id)).count > 1 {
            machines = Dictionary(listed.filter { $0.kind != .local || showsLocalMachine }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        }
        return (labels, cloud, machines)
    }

    // MARK: Generated inputs

    private struct Rand: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }
        mutating func next(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func bool() -> Bool { next(2) == 1 }
    }

    private let pool = (0..<8).map { WorkspaceID("w\($0)") }

    private func ids(_ r: inout Rand) -> [WorkspaceID] { pool.filter { _ in r.bool() } }

    @Test func orderedSelectionMatchesTheSwiftRule() {
        var r = Rand(state: 1)
        for _ in 0..<400 {
            let selection = Set(ids(&r)), listed = ids(&r).filter { selection.contains($0) }.shuffled(using: &r)
            let drawn = (ids(&r) + ids(&r)).shuffled(using: &r)
            let old = oldOrderedSelection(selection, listed: listed, drawn: drawn)
            let new = listed.count < selection.count
                ? RustSidebarModel.orderedSelection(selection, listed: listed, drawn: drawn) : listed
            #expect(new == old, "selection \(selection) listed \(listed) drawn \(drawn)")
        }
    }

    @Test func dropClosedMatchesTheSwiftRule() {
        var r = Rand(state: 2)
        for _ in 0..<400 {
            let selection = Set(ids(&r)), closed = Set(ids(&r))
            let active = r.bool() ? pool[r.next(pool.count)] : nil
            let successor = r.bool() ? pool[r.next(pool.count)] : nil
            let old = oldDropClosed(selection, active: active, closed: closed, successor: successor)
            let kept = RustSidebarModel.dropClosed(selection, active: active, closed: closed, successor: nil)
            #expect(kept != nil)
            guard let kept else { continue }
            var new = (kept.selection, active)
            if kept.moved, let after = RustSidebarModel.dropClosed(kept.selection, active: active, closed: closed, successor: successor) {
                new = (after.selection, after.active)
            }
            #expect(new.0 == old.0 && new.1 == old.1, "selection \(selection) active \(String(describing: active)) closed \(closed)")
        }
    }

    @Test func listMachinesMatchesTheSwiftRule() {
        var r = Rand(state: 3)
        let kinds: [SidebarMachine.Kind] = [.local, .cloud, .ssh, .server]
        let statuses: [SidebarMachine.Status] = [.connected, .connecting, .authFailed, .unreachable, .reconnecting, .failed, .disconnected]
        for _ in 0..<400 {
            let listed: [SidebarMachine] = (0..<r.next(5)).map { _ in
                var machine = SidebarMachine(id: MachineID("m\(r.next(3))"), name: "m", kind: kinds[r.next(kinds.count)],
                                             status: statuses[r.next(statuses.count)])
                machine.holdsStatusLabel = r.next(4) == 0
                return machine
            }
            let (groups, local) = (r.bool(), r.bool())
            let old = oldListMachines(listed, groupsByComputer: groups, showsLocalMachine: local)
            guard let reply = RustSidebarModel.listMachines(listed, attention: listed.map { Strings.attentionStatus($0.status) != nil },
                                                                groupsByComputer: groups, showsLocalMachine: local) else {
                Issue.record("sidebar_model listMachines answered nothing"); continue
            }
            var labels: [MachineID: String] = [:], machines: [MachineID: SidebarMachine] = [:]
            for at in reply.statusLabelsAt { labels[listed[at].id] = Strings.attentionStatus(listed[at].status) }
            for at in reply.markedAt { machines[listed[at].id] = listed[at] }
            #expect(labels == old.labels, "\(listed)")
            #expect(Set(reply.cloud.map { MachineID($0) }) == old.cloud)
            #expect(machines == old.machines, "\(listed) shows local \(local)")
        }
    }

    @Test func toggleMatchesTheSwiftRule() {
        for presentation in [SidebarPresentation.shown, .hidden] {
            for style in SidebarLayoutStyle.allCases {
                for railOpen in [false, true] {
                    for floating in [false, true] {
                        var (p, rail, float) = (presentation, railOpen, floating)
                        if style == .rail, p == .shown { rail.toggle() } else { p = p == .hidden ? .shown : .hidden }
                        if p == .shown, presentation == .hidden { float = false } // `presentation`'s didSet
                        let next = RustSidebarModel.toggle(presentation: presentation, style: style, railOpen: railOpen, floating: floating)
                        #expect(next?.changed == (p != presentation))
                        #expect(next?.view == RustSidebarModel.View(presentation: p == .hidden ? "hidden" : "shown",
                                                                    style: style == .rail ? "rail" : "standard",
                                                                    railOpen: rail, floating: float))
                    }
                }
            }
        }
    }
}
