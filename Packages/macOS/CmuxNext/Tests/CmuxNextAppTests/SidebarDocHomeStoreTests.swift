@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// Hang 611011b230 (Air-Blue, 4.0 s and 2.4 s): `SidebarDocument.spaces` and `room` ran once per daemon section on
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
}
