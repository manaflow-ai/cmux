@testable import CmuxNextApp
import CmuxNextAgentPane
import CmuxNextDaemonService
import Foundation
import Testing

/// Cloud v1 is off (Cloud is cloud-ts, 2026-12-04): a chat makes and wakes no v1 machine, and the app does not run
/// v1 runtime polling (`cloud.machine.list`) or the `/v1/wire/cloud` socket automatically at sign-in, activation,
/// wake, policy re-enable, or composer open (`cloudMachine.list`).
@Suite
@MainActor
struct CloudV1OffTests {
    @Test func aChatsMachineIsRefusedWhileV1IsOff() {
        #expect(throws: ActionFailure.self) { try CloudService.refuseV1Chat(off: true) }
    }

    /// `cloud.newWorkspacesInCloud` sends no New Workspace to the first Cloud while v1 is off.
    @Test func newWorkspacesStayOnThisMacWhileV1IsOff() {
        #expect(!CloudService.newWorkspacesGoToCloud(true, off: true))
        #expect(CloudService.newWorkspacesGoToCloud(true, off: false))
        #expect(!CloudService.newWorkspacesGoToCloud(false, off: false))
        // The kept flow's tests still run it: the guard is off in a test process.
        #expect(CloudService.newWorkspacesGoToCloud(true))
    }

    /// Automatic v1 `machineWire` (`/v1/wire/cloud`) and v1 `refresh()` (`cloud.machine.list`) stay off when v1 is off.
    @Test func v1RuntimeWireAndAutoRefreshStayOffWhileV1IsOff() {
        #expect(!CloudService.runsV1Runtime(off: true))
        #expect(CloudService.runsV1Runtime(off: false))
        // Off in a test process so kept tests still run.
        #expect(CloudService.runsV1Runtime())
    }

    /// `cloudMachine.list` on composer open returns account/team/plan immediately without calling v1 `refresh()` when v1 is off.
    @Test func composerInventorySkipsV1MachineListWhileV1IsOff() async {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let expectedPlan = AgentPaneCloudMachines.Plan(state: .active, id: "next_pro", maxSize: .xl)
        let answer = await AgentPaneCloudMachines.inventory(
            v1Off: true,
            age: AgentPaneCloudMachines.listAge,
            fresh: false,
            services: services,
            planReads: nil,
            readPlan: { expectedPlan }
        )
        #expect(answer.signedIn)
        #expect(answer.loaded)
        #expect(answer.complete)
        #expect(answer.machines.isEmpty)
        #expect(answer.plan == expectedPlan)
        #expect(!services.cloud.hasLoadedMachines)
    }

    /// The tests of the kept create and move run them: the guard is off in a test process.
    @Test func theGuardIsOffInATestProcess() throws {
        #expect(!CloudService.cloudV1Off)
        try CloudService.refuseV1Chat()
        try CloudService.refuseV1Chat(off: false)
    }
}
