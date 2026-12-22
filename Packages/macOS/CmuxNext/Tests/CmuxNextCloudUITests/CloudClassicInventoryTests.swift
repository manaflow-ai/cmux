import CmuxNextAgentPane
@testable import CmuxNextCloudUI
import Testing

@Suite struct CloudClassicInventoryTests {
    @Test func onlyActiveClassicPaidPlansListMachines() {
        typealias Plan = AgentPaneCloudMachines.Plan
        for id in ["go", "pro", "max", "founders", "team"] {
            #expect(Plan(state: .active, id: id).includesClassicCloud)
            #expect(!Plan(state: .noPlan, id: id).includesClassicCloud)
            #expect(!Plan(state: .unknown, id: id).includesClassicCloud)
        }
        for id in ["free", "next_plus", "next_pro", "next_max", "unknown", ""] {
            #expect(!Plan(state: .active, id: id).includesClassicCloud)
        }
        #expect(!Plan(state: .active).includesClassicCloud)
    }

    @Test func legacyPaidPlanWithoutPlanStateEnablesClassicOnly() {
        typealias Plan = AgentPaneCloudMachines.Plan
        let legacyTeam = JSONValue.object([
            "plan_id": .string("team"),
            "limits": .object(["max_active": .null]),
            "usage": .object(["active": .number(0)])
        ])
        #expect(Plan(classicPlanGet: legacyTeam).includesClassicCloud)
        #expect(Plan(planGet: legacyTeam) == .unknown)
        #expect(!Plan(classicPlanGet: .object(["plan_id": .string("free"), "limits": .object(["max_active": .number(0)])])).includesClassicCloud)
        #expect(!Plan(classicPlanGet: .object(["plan_state": .string("none"), "plan_id": .string("team")])).includesClassicCloud)
    }

    @Test func movedMachinesLeaveTheSidebarAndPausedMachinesRemain() {
        let vms = [
            CloudClassicVMs.VM(id: "a", name: "First", status: "running", stage: "ready"),
            CloudClassicVMs.VM(id: "b", name: "Second", status: "paused", stage: "paused"),
        ]
        let current = CloudClassicMigrationStatus.inventory(vms, status: .init(state: "moving", moved: ["a"]))
        #expect(current.machines.map(\.id) == ["b"])
        #expect(current.machines.first?.provider.hostsCloudChats == false)
        #expect(CloudClassicMigrationStatus.inventory(vms, status: .init(state: "moved")).machines.isEmpty)
    }
}
