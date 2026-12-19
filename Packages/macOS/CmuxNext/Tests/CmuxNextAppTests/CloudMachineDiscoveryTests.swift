@testable import CmuxNextApp
@testable import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import Testing

@MainActor @Suite
struct CloudMachineDiscoveryTests {
    @Test func appServerMachineRecordsMapToPaneRows() throws {
        let record = CmuxNextDaemon.JSONValue.object([
            "id": .string("vm-fixture"),
            "name": .string("build box"),
            "status": .string("paused"),
            "size": .object(["cpu": .number(4), "memory_mb": .number(16_384), "disk_mb": .number(65_536)]),
        ])
        let machine = try #require(CloudMachine(next: record))
        let row = AgentPaneCloudMachines.paneMachine(machine)

        #expect(row.id == "vm-fixture")
        #expect(row.name == "build box")
        #expect(row.stage == "paused")
        #expect(row.size?.cpu == 4 && row.size?.memoryMb == 16_384 && row.size?.diskMb == 65_536)
    }

    @Test(arguments: [
        (CloudMachine.Status.running, "ready"),
        (.paused, "paused"),
        (.pausing, "paused"),
        (.provisioning, "creating"),
        (.starting, "booting"),
        (.failed, "failed"),
        (.deleting, "failed"),
        (.destroyed, "failed"),
        (.unknown, "failed"),
    ])
    func lifecycleStatusesKeepCloudRowsVisible(status: CloudMachine.Status, stage: String) throws {
        let machine = CloudMachine(id: "vm-\(status.rawValue)", status: status, displayName: "fixture")
        let row = AgentPaneCloudMachines.paneMachine(machine)
        #expect(row.stage == stage)
    }
}
