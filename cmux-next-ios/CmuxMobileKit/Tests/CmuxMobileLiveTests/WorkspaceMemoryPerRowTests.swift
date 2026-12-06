#if os(iOS)
import CmuxMobileModel
import Darwin
import Foundation
import Testing
@testable import CmuxMobileLive

/// Where a workspace's bytes sit on the phone, layer by layer, at 5,000 workspaces of a usual
/// shape (one screen, two panes, four tabs). The numbers decide what a disk copy would save: they
/// print as `WSMEM` lines, and the bounds below only keep a layer from growing several times over.
@MainActor
@Suite(.serialized) struct WorkspaceMemoryPerRowTests {
    static let count = 5_000

    private static func heap() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return stats.size_in_use
    }

    nonisolated(unsafe) static var diag: [String] = []
    static let t0 = ProcessInfo.processInfo.systemUptime
    static func note(_ what: String) {
        let p = WorkspacePayloads.shared.stats
        diag.append(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - t0)
                    + " heap=\(heap()) payloads mem=\(p.memoryRows) disk=\(p.diskRows) writes=\(p.writes) \(what)")
    }
    /// Background churn: heap reads 20 ms apart with nothing done between them.
    static func churn(_ label: String) {
        var reads: [Int] = []
        for _ in 0..<10 { reads.append(heap()); usleep(20_000) }
        let deltas = zip(reads.dropFirst(), reads).map { $0 - $1 }
        note("churn \(label): \(deltas)")
    }

    /// The Mac's `list-workspaces` reply for `count` workspaces.
    static func reply(_ count: Int) throws -> Data {
        let rows: [[String: Any]] = (1...count).map { index in
            let base = index * 10
            func tab(_ offset: Int, agent: Bool) -> [String: Any] {
                var tab: [String: Any] = ["surface": base + offset, "kind": "pty", "title": "codex: fix the flaky reconnect test \(index)",
                                          "cwd": "/Users/someone/Development/project-\(index % 40)/worktrees/task-\(index)"]
                if agent { tab["conversation"] = ["agent_session": ["session": "0199c0de-5eed-7000-8000-\(base + offset)", "harness": "codex"]] }
                return tab
            }
            return ["id": index, "key": "w\(index)", "name": "Workspace \(index): the task at hand", "resource_id": "ws_\(index)",
                    "screens": [["id": base, "active": true, "active_pane": base, "panes": [
                        ["id": base, "active_tab": 0, "tabs": [tab(1, agent: true), tab(2, agent: false)]],
                        ["id": base + 5, "active_tab": 0, "tabs": [tab(6, agent: true), tab(7, agent: false)]],
                    ]]]]
        }
        let data: [String: Any] = ["workspace_revision": 1, "registry_id": "r", "workspaces": rows]
        return try JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
    }

    /// Bytes of heap a held value costs a workspace.
    private static func cost<Held>(_ label: String, _ make: () throws -> Held) rethrows -> (held: Held, bytes: Int) {
        let before = heap()
        note("before \(label)")
        let held = try make()
        let after = heap()
        let bytes = (after - before) / count
        note("after \(label): delta \(after - before) = \(bytes) a workspace")
        print("WSMEM \(label)=\(bytes) bytes a workspace")
        return (held, bytes)
    }

    /// It reads the process's whole heap (`malloc_zone_statistics`), so it runs only in a run of its own
    /// (`CMUX_KIT_MEASURED_ALONE=1`: each simulator run of the kit runs it after the rest, alone, through
    /// scripts/ci/ios_kit_measured_alone.py). Beside the other suites of the kit, their allocations and frees landed
    /// between its two reads, and in two whole-kit runs a layer read 0 bytes a workspace ("light.bytes > 0", then
    /// "raw.bytes > 0 && tree.bytes > 0") (T54). The file is iOS only: the numbers are the phone's, and the measured
    /// pass takes iOS-only files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "reads the process's whole heap: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func whereAWorkspacesBytesSit() async throws {
        Self.diag = []
        Self.churn("at start")
        defer { Attachment.record(Self.diag.joined(separator: "\n"), named: "wsmem-diag.txt") }
        let reply = try Self.reply(Self.count)
        print("WSMEM reply=\(reply.count / Self.count) bytes a workspace on the wire")

        // The Mac's rows as the projection keeps them for its deltas.
        let raw = try Self.cost("rawRows") { try JSONSerialization.jsonObject(with: reply) }
        // The tree the app reads.
        let tree = try Self.cost("tree") { try DaemonTree(reply: reply, macID: "m") }
        #expect(tree.held.workspaces.count == Self.count)
        // Both, and the projection's own indexes, as one Mac's line holds them.
        let before = Self.heap()
        let projection = WorkspaceProjection()
        _ = try await projection.reset(snapshot: reply, macID: "m")
        let line = (Self.heap() - before) / Self.count
        print("WSMEM projection=\(line) bytes a workspace")

        // The store's rows alone (their strings and tabs are the tree's own until one changes).
        let rows = tree.held.workspaces
        let store = Self.cost("storeBesideTree") { AppStore(teams: [], activeTeamID: "", workspaces: rows, feed: []) }
        // The same rows with nothing of a tab kept: what an index of every workspace would hold.
        let light = Self.cost("lightRows") {
            rows.map { row -> Workspace in
                var copy = Workspace(id: String(row.id), macID: "m", title: String(row.title), directory: String(row.directory),
                                     tabs: [], lastActivityAt: row.lastActivityAt)
                copy.sidebarIndex = row.sidebarIndex
                return copy
            }
        }
        Self.churn("after light")
        for i in 1...4 { _ = Self.cost("lightAgain\(i)") { rows.map { row -> Workspace in
            Workspace(id: String(row.id), macID: "m", title: String(row.title), directory: String(row.directory),
                      tabs: [], lastActivityAt: row.lastActivityAt) } } }
        Self.churn("after light x4")
        // A row on disk.
        let disk = try JSONEncoder().encode(rows).count / Self.count
        print("WSMEM disk=\(disk) bytes a workspace as JSON")

        #expect(raw.bytes > 0 && tree.bytes > 0 && light.bytes > 0)
        #expect(store.held.workspaces.count == Self.count)
        #expect(raw.bytes < 40_000 && tree.bytes < 20_000 && line < 60_000)
        _ = (raw.held, projection)
    }
}
#endif
