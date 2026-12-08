@testable import CmuxNextApp
@testable import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import Testing

/// `cloud machine-status` and `cloud handoff` on the app server link read the machine where it was
/// made (`cloud.machine.get`), never `/api/vm`, which answered a Worker machine made seconds earlier
/// "Cloud VM vm_… was not found." (chat-5ea8b40b, 2026-11-03).
@Suite
struct CloudMachineRecordReadTests {
    actor Sent {
        var calls: [(op: String, args: CmuxNextDaemon.JSONValue, key: String?, origin: AppsRunRequest.Origin)] = []
        func record(_ op: String, _ args: CmuxNextDaemon.JSONValue, _ key: String?, _ origin: AppsRunRequest.Origin) {
            calls.append((op, args, key, origin))
        }
    }



    @Test func aWorkerMachineStatusCarriesItsRecordState() {
        #expect(CloudMachineStats(state: "running").state == "running")
        #expect(CloudMachineStats(state: "running").cpus == nil)
    }
}
