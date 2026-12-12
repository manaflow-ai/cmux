import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Testing

#if DEBUG
/// The launch record (`launch-record.bin`, what the next launch's stage 0 plans its first window from) at the size
/// of a long session. The app put one sidebar row per listed workspace into it, read through a snapshot of every
/// row on the main thread at each save. The record's format is bounded at 64 KiB, so from about 1,100 workspaces
/// on the encoder refused every save: the file stayed as an earlier launch left it, and all that said so was a log
/// line per save. No reader reads the rows (cmux-launch-shell plans from the windows).
///
/// Here: a window the app opened over 200 and over 1,600 workspaces, the app's own snapshot of the record
/// (`AppServices.launchRecordSnapshot`), and the app's own encoder (cmux-launch-record through
/// `LaunchRecordEncoding.write`). The main thread converts no sidebar row for the record, the encoder takes the
/// save at both sizes, no save is refused, and the file has the same bytes at both.
///
/// The sizes: 200, and 1,600 because that is the first round size at which the rows alone, at 41 bytes of id and
/// framing each, are past the bound whatever their titles (the fixture's ids are as long as the daemon's).
/// `CMUX_TEST_LAUNCH_RECORD_SIZES=200,1600,15000` picks the sizes (a window over 15,000 workspaces takes minutes to
/// build in a Debug test process, so it is not a default).
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)))
struct LaunchRecordAtScaleTests {
    nonisolated static let sizes: [Int] = {
        let named = (ProcessInfo.processInfo.environment["CMUX_TEST_LAUNCH_RECORD_SIZES"] ?? "").split(separator: ",").compactMap { Int($0) }
        return named.isEmpty ? [200, 1_600] : named
    }()

    /// A workspace id of 35 bytes, as the daemon's are.
    nonisolated static func key(_ index: Int) -> String { "ws_" + String(repeating: "0", count: 27) + String(10_000 + index) }

    /// Sidebar rows converted on the main thread for a snapshot so far (`snapshot_rows_main`, the sidebar's own
    /// counter: `SidebarSnapshot.init` counts every row it converts). Only this test's thread moves it while the
    /// test holds the main thread.
    static func rowsConvertedOnMain() -> Int { SidebarView.perfCounters(reset: false)["snapshot_rows_main"] ?? 0 }

    /// A window the app opened (`WindowManager.openWindow`, as every window of the app is) that lists `total`
    /// workspaces of one session, with its sidebar's rows in place.
    @MainActor final class Fixture {
        let services: AppServices
        let controller: WindowController

        init(total: Int) throws {
            _ = NSApplication.shared
            services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.machines.local.store
            let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["personal-mixed-order-v1"]}"#
            let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            let keys = (0..<total).map { LaunchRecordAtScaleTests.key($0) }
            var tree = DaemonTree(registryID: "s-local", workspaces: keys.enumerated().map { index, key in
                WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key), name: "Workspace \(index)", screens: [])
            })
            tree.personal = PersonalState(sessions: [SessionRecord(id: "s-local")], workspaces: keys.enumerated().map {
                PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: $1), index: $0)
            })
            store.apply(snapshot: tree)
            services.windows.ordersWindowsIn = false
            controller = try #require(services.windows.openWindow(workspaces: keys, frame: CGRect(x: 120, y: 120, width: 900, height: 600)))
            controller.sidebar.sameTurn.syncNow(rows: true)
        }

        func close() {
            controller.teardown()
            controller.window?.close()
        }
    }

    @Test func theRecordReadsNoSidebarRowAndHasTheSameBytesAtEverySessionSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "launch-record-scale-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var bytes: [Int] = []
        for total in Self.sizes {
            // One turn of the main thread: the window, the record as the app takes it, and what the rows cost before.
            let fixture = try Fixture(total: total)
            let model = fixture.controller.sidebar.model
            let listed = model.allWorkspaces
            let rowBytes = listed.reduce(0) { $0 + 6 + $1.id.rawValue.utf8.count + $1.title.utf8.count }
            let before = Self.rowsConvertedOnMain()
            let record = fixture.services.launchRecordSnapshot(images: [:], socketPath: "/tmp/cmux-launch-record-scale.sock")
            let converted = Self.rowsConvertedOnMain() - before
            _ = SidebarSnapshot(model) // what the record's rows were read from: the counter counts this list
            let counted = Self.rowsConvertedOnMain() - before
            let window = fixture.controller.state.id
            fixture.close()

            try #require(listed.count == total, "fixture: the sidebar lists \(listed.count) workspaces, not \(total)")
            #expect(total < 1_600 || rowBytes > 64 * 1024, "fixture: \(total) rows of the old record take \(rowBytes) bytes, under its bound")
            #expect(counted == total, "fixture: the counter counted \(counted) rows of a snapshot of \(total)")
            #expect(converted == 0, "the launch record converted \(converted) sidebar rows on the main thread among \(total) workspaces")
            #expect(record.windows.contains { $0.id == window }, "the record holds the window")

            // The app's own encoder, through the writer that counts what it answers.
            let work = BackgroundWork(cpuWidth: 1, label: "test.launch-record.scale")
            let url = directory.appending(path: "launch-record-\(total).bin", directoryHint: .notDirectory)
            let writer = LaunchRecordWriter(url: url, work: work) { record }
            await writer.flush()
            await work.shutdown()
            #expect(writer.saves == LaunchRecordSaves(written: 1, refused: 0), "among \(total) workspaces the encoder refused the save: \(writer.saves)")
            bytes.append((try? Data(contentsOf: url).count) ?? -1)
        }
        print("LAUNCH-RECORD-SCALE workspaces=\(Self.sizes) record_bytes=\(bytes)")
        let first = try #require(bytes.first)
        #expect(first > 0 && first < 4096, "the record of one window takes \(first) bytes")
        #expect(bytes.allSatisfy { $0 == first }, "the record's bytes among \(Self.sizes) workspaces: \(bytes)")
    }

    /// `debug.windows` reports the record's saves of this launch (`launch_record`): a check reads `refused` there,
    /// so a record that stopped saving is seen without reading the log.
    @Test func debugWindowsReportsTheLaunchRecordsSaves() async throws {
        let fixture = try Fixture(total: 2)
        defer { fixture.close() }
        let router = ControlRouter(identity: ControlIdentity(version: "1.0", build: "1", bundleID: "com.cmuxterm.app.debug.test", tag: "test",
                                                             processID: getpid()),
                                   executor: RegistryControlBridge(registry: fixture.services.registry), settings: nil)
        router.register(DebugWindowsControl.methods(fixture.services))
        let report = try await router.handle(ControlRequest(id: "1", method: "debug.windows", params: [:])).get()
        let saves = try #require(report.objectValue?["launch_record"]?.objectValue, "debug.windows has no launch_record: \(report)")
        #expect(saves["refused"] == .number(0))
        #expect(saves["written"]?.doubleValue != nil)
        #expect(Set(saves.keys) == ["written", "refused"])
    }
}
#endif
