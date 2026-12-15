@testable import CmuxNextApp
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The sidebar snapshot (what the next launch draws first) was converted on the main thread at the end of every
/// structural pass that followed any row write: every listed row, seven strings each, for a value nothing in the
/// running app reads. With `SidebarSnapshot.defersConversion` the recorder hands over the model's sections as
/// they are and the store's actor converts them: the main thread reads no row, and the saved file is the same.
@MainActor
@Suite(.serialized)
struct SidebarSnapshotOffMainTests {
    private static func row(_ index: Int, machine: String) -> SidebarWorkspace {
        var ws = SidebarWorkspace(id: WorkspaceID("ws-\(machine)-\(index)"), machineID: MachineID(machine), title: "title \(index)",
                                  directory: "~/Projects/repo-\(index)", branch: "lane/branch-\(index)", process: "claude",
                                  status: "status \(index) " + String(repeating: "x", count: 60), ports: "3000, 5173",
                                  pullRequest: "#\(40000 + index)", kind: .harness, kindBrand: "claude")
        ws.notificationText = "notification \(index) " + String(repeating: "y", count: 80)
        return ws
    }

    /// Two machine sections of `total / 2` rows each; in each, every tenth run of five rows is a group.
    private static func sections(_ total: Int) -> [SidebarSection] {
        ["local", "remote"].map { machine in
            var nodes: [SidebarNode] = []
            var index = 0
            while index < total / 2 {
                if index % 50 == 0, index + 5 <= total / 2 {
                    let members = (index ..< index + 5).map { row($0, machine: machine) }
                    nodes.append(.group(SidebarGroup(id: GroupID("group-\(machine)-\(index)"), name: "Group \(index)", workspaces: members)))
                    index += 5
                } else {
                    nodes.append(.workspace(row(index, machine: machine)))
                    index += 1
                }
            }
            let kind: SidebarMachine.Kind = machine == "local" ? .local : .ssh
            return SidebarSection(kind: .machine(SidebarMachine(id: MachineID(machine), name: machine, kind: kind)), isCollapsed: false, nodes: nodes)
        }
    }

    private static func file() -> SidebarSnapshotFile {
        let directory = FileManager.default.temporaryDirectory.appending(path: "sidebar-snapshot-off-main-\(UUID().uuidString)")
        return SidebarSnapshotFile(url: directory.appending(path: SidebarSnapshotFile.fileName), report: { _ in })
    }

    private static func store(_ file: SidebarSnapshotFile?) -> SidebarSnapshotStore {
        SidebarSnapshotStore(file: file, debounce: .seconds(3600))
    }

    private static func rows(_ snapshot: SidebarSnapshot?) -> Int {
        snapshot?.workspaceIDs.count ?? -1
    }

    /// (a) The main thread converts no row at 40, 1,500 and 15,000 listed rows; without the switch it converts all.
    @Test(arguments: [40, 1_500, 15_000])
    func theMainThreadConvertsNoRow(_ total: Int) async {
        let model = SidebarModel(sections: Self.sections(total))
        for deferred in [false, true] {
            let store = Self.store(nil)
            let before = SidebarPerfCounters.count(.snapshotRowsMain)
            let source = SidebarSnapshot.Source(model, deferred: deferred) // what the recorder does on the main actor
            let onMain = SidebarPerfCounters.count(.snapshotRowsMain) - before
            #expect(onMain == (deferred ? 0 : total), "rows converted on the main thread, switch \(deferred ? "on" : "off"), \(total) rows")
            await store.record(source, window: "window", sequence: 1)
            #expect(SidebarPerfCounters.count(.snapshotRowsMain) - before == (deferred ? 0 : total), "after the store took it")
            #expect(Self.rows(await store.document.snapshot(for: "window", fallback: false)) == total)
            await store.flush()
        }
    }

    /// The switch is on unless the app's environment says 0: a plain launch hands the list over, and the main thread
    /// converts no row of it.
    @Test func theSwitchIsOnUnlessTheEnvironmentSaysZero() {
        let off = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_SNAPSHOT_OFF_MAIN"] == "0"
        #expect(SidebarSnapshot.defersConversion == !off)
        let before = SidebarPerfCounters.count(.snapshotRowsMain)
        let source = SidebarSnapshot.Source(SidebarModel(sections: Self.sections(40))) // what the recorder calls
        let onMain = SidebarPerfCounters.count(.snapshotRowsMain) - before
        switch source {
        case .handedOver:
            #expect(!off, "with 0 in the environment the default still hands the list over")
            #expect(onMain == 0, "the default converted rows on the main thread")
        case .converted:
            #expect(off, "the default converts on the main actor")
            #expect(onMain == 40)
        }
    }

    /// (b) The same passes saved with the switch on and off write the same file: a first list, rows written in place,
    /// a reorder, a second window, a space bar change, a closed window.
    @Test func theSavedFileIsTheSame() async throws {
        let files = [Self.file(), Self.file()]
        let stores = [Self.store(files[0]), Self.store(files[1])]
        let models = [SidebarModel(sections: Self.sections(400)), SidebarModel(sections: Self.sections(60))]
        var sequence: UInt64 = 0
        func pass(_ model: SidebarModel, _ window: String) async {
            sequence += 1
            for mode in 0 ..< 2 {
                await stores[mode].record(SidebarSnapshot.Source(model, deferred: mode == 1), window: window, sequence: sequence)
            }
        }
        await pass(models[0], "window-0")
        // Rows written in place (a title, a status, a notification), no structural set.
        for index in [3, 77, 120] {
            var changed = Self.row(index, machine: "local")
            changed.title = "renamed \(index)"
            changed.status = "new status \(index)"
            changed.notificationText = String(repeating: "z", count: 400) // over the saved text limit
            #expect(models[0].patchWorkspaces([changed]))
            await pass(models[0], "window-0")
        }
        await pass(models[1], "window-1")
        // A reorder: the second section's rows reversed.
        var reordered = models[0].sections
        reordered[1].nodes.reverse()
        models[0].setSections(reordered)
        await pass(models[0], "window-0")
        models[1].profiles = [SidebarProfile(id: ProfileKey("space-1"), name: "Work"), SidebarProfile(id: ProfileKey("space-2"), name: "Home")]
        models[1].activeProfileID = ProfileKey("space-2")
        await pass(models[1], "window-1")
        // A third window, saved and then closed.
        await pass(SidebarModel(sections: Self.sections(20)), "window-closed")
        for store in stores { await store.forget(window: "window-closed") }
        for store in stores { await store.flush() }
        // The files hold the same document, byte for byte once their JSON keys are sorted (the writer's encoder does
        // not sort them, so two writes of one document may order an object's keys differently).
        let written = try files.map { try Data(contentsOf: $0.url) }
        #expect(written[0].count == written[1].count)
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        let canonical = try files.map { try sorted.encode(try #require($0.read())) }
        #expect(canonical[0] == canonical[1])
        #expect(canonical[0].count > 400 * 100)
        #expect(await stores[0].document == stores[1].document)
        let document = try #require(files[1].read())
        #expect(document.windows.map(\.windowID) == ["window-1", "window-0"])
        #expect(Self.rows(document.snapshot(for: "window-0", fallback: false)) == 400)
        let titles = document.snapshot(for: "window-0", fallback: false)?.sections.flatMap(\.nodes).compactMap(\.workspace?.title) ?? []
        #expect(titles.contains("renamed 77"))
    }

    /// (c) A quit's flush writes what was handed over, without waiting for the 500 ms write.
    @Test func aFlushWritesTheHandedOverList() async throws {
        let file = Self.file()
        let store = Self.store(file)
        await store.record(SidebarSnapshot.Source(SidebarModel(sections: Self.sections(200)), deferred: true), window: "window", sequence: 1)
        #expect(await store.writeCount == 0)
        await store.flush()
        #expect(await store.writeCount == 1)
        #expect(Self.rows(file.read()?.snapshot(for: "window", fallback: false)) == 200)
    }

    /// (d) Hand-offs that land out of order: the newest one stays, and the late one converts no row.
    @Test func aLateHandOffNeverRollsAWindowBack() async {
        let old = SidebarModel(sections: Self.sections(20)), new = SidebarModel(sections: Self.sections(80))
        for deferred in [false, true] {
            let store = Self.store(nil)
            await store.record(SidebarSnapshot.Source(new, deferred: deferred), window: "window", sequence: 2)
            await store.record(SidebarSnapshot.Source(old, deferred: deferred), window: "window", sequence: 1)
            #expect(Self.rows(await store.document.snapshot(for: "window", fallback: false)) == 80)
            // A closed window forgets its order: the window opened again starts its own.
            await store.forget(window: "window")
            await store.record(SidebarSnapshot.Source(old, deferred: deferred), window: "window", sequence: 1)
            #expect(Self.rows(await store.document.snapshot(for: "window", fallback: false)) == 20)
            await store.flush()
        }
    }

    /// (e) What holding the handed-over sections costs the next row written in place: the copy of the section list and
    /// of the written section's node list, and of nothing else (the other section's nodes stay shared).
    @Test(arguments: [1_500, 15_000])
    func aHeldCopyCostsTheWrittenSectionsNodeListOnly(_ total: Int) {
        func address(_ nodes: [SidebarNode]) -> UnsafeRawPointer? { nodes.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } }
        let model = SidebarModel(sections: Self.sections(total))
        var counter = 0
        func write() -> Double {
            counter += 1
            var changed = Self.row(7, machine: "local")
            changed.title = "written \(counter)"
            let start = SpaceSwitchBench.threadCPU()
            #expect(model.patchWorkspaces([changed]))
            return (SpaceSwitchBench.threadCPU() - start) * 1e6
        }
        _ = write() // the row index is built once
        var alone: [Double] = [], held: [Double] = []
        for _ in 0 ..< 31 {
            alone.append(write())
            let inputs = SidebarSnapshot.Inputs(model)
            held.append(write())
            #expect(address(inputs.sections[1].nodes) == address(model.sections[1].nodes), "the section not written keeps its nodes")
            #expect(address(inputs.sections[0].nodes) != address(model.sections[0].nodes), "the written section's nodes were copied")
            #expect(inputs.sections[0].nodes != model.sections[0].nodes)
        }
        let a = SpaceSwitchBench.percentile(alone, 0.5), h = SpaceSwitchBench.percentile(held, 0.5)
        print(String(format: "SIDEBAR-SNAPSHOT-COW rows=%d: one row written in place, median of 31: alone %.1f us, with the sections held %.1f us (max %.1f us)",
                     total, a, h, held.max() ?? 0))
        // Converting every row on the main thread instead: what the held copy replaces.
        let start = SpaceSwitchBench.threadCPU()
        _ = SidebarSnapshot(model)
        print(String(format: "SIDEBAR-SNAPSHOT-COW rows=%d: converting every row on the main thread %.1f us", total, (SpaceSwitchBench.threadCPU() - start) * 1e6))
    }
}
