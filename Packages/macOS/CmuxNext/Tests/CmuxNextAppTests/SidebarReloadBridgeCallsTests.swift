import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Measurement: what one full reload of the sidebar list sends across the Swift<->Rust bridge, per op, at 1,500 rows
/// (the large-session benchmark counts about one bridge call per listed row for each action that reloads the list).
/// Prints `SIDEBAR-RELOAD-BRIDGE` lines; asserts nothing about the counts.
@MainActor @Suite(.serialized)
struct SidebarReloadBridgeCallsTests {
    static func sections(_ total: Int) -> [SidebarSection] {
        var nodes: [SidebarNode] = []
        for index in 0 ..< total {
            var ws = SidebarWorkspace(id: WorkspaceID("ws-\(index)"), title: "title \(index)", directory: "~/Projects/repo-\(index)",
                                      branch: "lane/branch-\(index)", process: "claude", kind: .harness, kindBrand: "claude")
            if index % 7 == 0 { ws.unread = .count(2) }
            if index % 5 == 0 { ws.activity = .working(progress: nil) }
            nodes.append(.workspace(ws))
        }
        return [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), isCollapsed: false, nodes: nodes)]
    }

    static func measure(_ label: String, _ body: () -> Void) {
        let meter = BridgeByteMeter()
        let start = SpaceSwitchBench.threadCPU()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        let ms = (SpaceSwitchBench.threadCPU() - start) * 1000
        let reading = meter.reading
        print(String(format: "SIDEBAR-RELOAD-BRIDGE %@: %.1f ms, calls=%d sent=%d received=%d", label, ms, reading.calls, reading.sent, reading.received))
        for line in reading.summary.split(separator: "\n").prefix(8) { print("SIDEBAR-RELOAD-BRIDGE   \(line)") }
    }

    @Test(arguments: [1_500])
    func whatAReloadSends(_ total: Int) {
        let model = SidebarModel(sections: Self.sections(total))
        let list = SidebarListView(model: model)
        list.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        Self.measure("first reload rows=\(total)") { list.reload(animated: false) }
        Self.measure("second reload, nothing changed") { list.reload(animated: false) }
        guard case var .workspace(row) = Self.sections(total)[0].nodes[9] else { return }
        row.title = "renamed"
        _ = model.patchWorkspaces([row])
        Self.measure("reload after one row written in place") { list.reload(animated: false) }
        var moved = model.sections
        moved[0].nodes.swapAt(3, 400)
        Self.measure("setSections with two rows swapped") { model.setSections(moved) }
        Self.measure("reload after the swap") { list.reload(animated: false) }
        model.activeWorkspaceID = WorkspaceID("ws-700")
        Self.measure("reload after a selection change") { list.reload(animated: false) }
    }

    /// What wheel ticks over the sidebar of a window with 1,500 listed rows cost: reloads, rows configured and bridge
    /// calls, by the process-wide counters (the frames that follow the events are counted too), and the ops of the
    /// part that runs inside the event's own turn.
    @Test func whatWheelTicksSend() async throws {
        let fixture = try await SidebarConformanceTests.Fixture(total: 3_000)
        defer { fixture.close() }
        _ = await fixture.diffs()
        let services = fixture.bench.services
        func wheel(_ dy: Double, _ count: Double) -> BridgeByteMeter.Reading {
            let meter = BridgeByteMeter()
            BridgeByteMeter.$current.withValueInTask(meter) {
                _ = DebugSidebarWheel.post(["x": .number(120), "y": .number(400), "dy": .number(dy), "count": .number(count)], services: services)
            }
            return meter.reading
        }
        for (label, dy, count, times) in [("scroll", -40.0, 3.0, 8), ("fling", -400.0, 12.0, 6)] {
            _ = SidebarView.perfCounters(reset: true)
            var inTurn = BridgeByteMeter.Reading()
            for _ in 0 ..< times {
                let reading = wheel(dy, count)
                for (op, value) in reading.ops {
                    inTurn.ops[op, default: .init()].calls += value.calls
                    inTurn.ops[op, default: .init()].sent += value.sent
                    inTurn.ops[op, default: .init()].received += value.received
                }
                try await Task.sleep(for: .milliseconds(60))
            }
            let counts = SidebarView.perfCounters(reset: false)
            let shown = ["list_reloads", "section_sets", "row_configures", "ffi_calls", "scroll_realizes", "layout_rows"].map { "\($0)=\(counts[$0] ?? 0)" }
            print("SIDEBAR-RELOAD-BRIDGE wheel \(label) x\(times): " + shown.joined(separator: " ") + "; in the event's turn calls=\(inTurn.calls)")
            for line in inTurn.summary.split(separator: "\n").prefix(5) { print("SIDEBAR-RELOAD-BRIDGE   \(line)") }
        }
    }
}
