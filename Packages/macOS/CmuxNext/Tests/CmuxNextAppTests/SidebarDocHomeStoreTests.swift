@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextWakeups
import Foundation
import Testing

/// Hang 611011b230 (a fleet host, 4.0 s and 2.4 s): `SidebarDocument.spaces` and `room` ran once per daemon section on
/// every sidebar pass, and each read `stores().first`, which rebuilt `MachineRegistry.daemons` (every cloud, SSH and
/// server session, retained) to take only the local store. They now read the home store without building the list.
@MainActor @Suite struct SidebarDocHomeStoreTests {
    @Test func spacesAndRoomNeverBuildTheMachineList() {
        let home = DaemonStore(), other = DaemonStore()
        var builds = 0
        let document = SidebarDocument(stores: { builds += 1; return [home, other] }, machine: { _ in nil }, home: { home })
        home.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.profiles.rawValue], generation: DaemonGeneration(rawValue: "spaces")))
        for _ in 0..<1_000 { _ = document.spaces; _ = document.room("prof_work") }
        #expect(document.room("prof_work") == "prof_work")
        #expect(builds == 0, "each spaces/room read rebuilt every machine's store list: \(builds) builds")
    }

    /// Without `home`, the first of `stores` is still the home store (tests and older callers).
    @Test func withoutAHomeTheFirstStoreIsHome() {
        let home = DaemonStore()
        let document = SidebarDocument(stores: { [home, DaemonStore()] }, machine: { _ in nil })
        #expect(document.room("prof_work") == nil)
        home.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.profiles.rawValue], generation: DaemonGeneration(rawValue: "spaces")))
        #expect(document.room("prof_work") == "prof_work")
    }

    /// The app's document reads the local daemon's store, whatever other machines are registered.
    @Test func theAppsDocumentHomeIsTheLocalDaemon() {
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.daemon.store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.profiles.rawValue],
                                                           generation: DaemonGeneration(rawValue: "spaces")))
        #expect(services.sidebarDoc.room("prof_work") == "prof_work")
    }

    /// Before/after in one harness: the old read (`stores().first` over the app's list) against the home read, with
    /// 64 SSH machines registered and 64 sections x 2 reads per pass (`spaces` + `room`), 200 passes.
    @Test func measuredBeforeAfter() throws {
        let machines = MachineRegistry(local: DaemonService())
        for index in 0..<64 {
            let host = try SSHHost(destination: SSHDestination(parsing: "leo@m\(index).example.ts.net"))
            machines.add(SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                           paths: SSHPaths(root: URL(fileURLWithPath: "/private/tmp/sidebar-doc-home-\(index)")),
                                           environment: { [:] }, mainWork: MainWorkScheduler(budget: MainFrameBudget())))
        }
        let stores: @MainActor () -> [DaemonStore] = { machines.daemons.map(\.store) }
        let before = SidebarDocument(stores: stores, machine: { _ in nil })
        let after = SidebarDocument(stores: stores, machine: { _ in nil }, home: { machines.local.store })
        func run(_ document: SidebarDocument) -> Duration {
            ContinuousClock().measure { for _ in 0..<(200 * 64) { _ = document.spaces; _ = document.room("prof_work") } }
        }
        _ = run(before); _ = run(after)
        let old = run(before), new = run(after)
        print("hang-611011b230 measure: before \(old) after \(new) (64 SSH machines, 200 passes x 64 sections)")
        #expect(new < old, "before \(old) after \(new)")
    }
}
