import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextCloudUI
import CmuxNextDaemon
import Testing

@MainActor @Suite struct CloudClassicInventoryTests {
    @Test func onlyActiveClassicPaidPlansListMachines() {
        typealias Plan = AgentPaneCloudMachines.Plan
        for id in ["go", "plus", "pro", "max", "team"] {
            #expect(Plan(state: .active, id: id).includesClassicCloud)
            #expect(!Plan(state: .noPlan, id: id).includesClassicCloud)
            #expect(!Plan(state: .unknown, id: id).includesClassicCloud)
        }
        for id in ["free", "founders", "next_plus", "next_pro", "next_max", "unknown", ""] {
            #expect(!Plan(state: .active, id: id).includesClassicCloud)
        }
        #expect(!Plan(state: .active).includesClassicCloud)
    }

    @Test func legacyPaidPlanWithoutPlanStateEnablesClassicOnly() {
        typealias Plan = AgentPaneCloudMachines.Plan
        let legacyPro = JSONValue.object([
            "plan_id": .string("pro"),
            "limits": .object(["max_active": .null]),
            "usage": .object(["active": .number(0)])
        ])
        #expect(Plan(classicPlanGet: legacyPro).includesClassicCloud)
        #expect(Plan(planGet: legacyPro) == .unknown)
        #expect(!Plan(classicPlanGet: .object(["plan_id": .string("free"), "limits": .object(["max_active": .number(0)])])).includesClassicCloud)
        #expect(!Plan(classicPlanGet: .object(["plan_state": .string("none"), "plan_id": .string("pro")])).includesClassicCloud)
    }

    /// ⌘Y's machine: the shown one, the last opened, a running one, then any that has not failed.
    @Test func newWorkspacePicksTheMachineClassicWould() {
        typealias C = ClassicCloudController
        let machines: [(id: String, state: ClassicCloudMachineSession.State)] = [("broken", .failed), ("asleep", .paused), ("up", .ready)]
        #expect(C.resolve(current: "asleep", last: "up", machines: machines) == "asleep")
        #expect(C.resolve(current: "local", last: "asleep", machines: machines) == "asleep")
        #expect(C.resolve(current: nil, last: "broken", machines: machines) == "up")
        #expect(C.resolve(current: nil, last: nil, machines: [("asleep", .paused)]) == "asleep")
        #expect(C.resolve(current: nil, last: nil, machines: [("broken", .failed)]) == nil)
    }

    @Test func theNewMachineDialogOffersOnlyThePlansSizes() {
        #expect(ClassicCloudController.newMachineSpec(name: "", memoryMb: nil, options: []).fields.count == 1)
        let spec = ClassicCloudController.newMachineSpec(name: "box", memoryMb: 8192, options: [8192, 4096])
        #expect(spec.fields.count == 2)
        #expect(spec.buttons.map(\.id).contains("create"))
        #expect(ClassicCloudStrings.size(memoryMb: 4096).contains("4"))
    }

    /// Without a paid Classic plan the keys stay NEXT Cloud's: this controller takes no run.
    @Test func anAccountWithoutClassicTakesNoRun() {
        let controller = ClassicCloudController(inventory: CloudClassicAppWiring(), host: .init(
            window: { nil }, currentMachine: { nil }, show: { _ in }, createWorkspace: { _ in "" }, errorText: { "\($0)" }, nextCloudOpen: { false }))
        #expect(controller.effect("newCloudMachine", ActionInvocation(origin: .user)) == nil)
        #expect(controller.effect("newCloudWorkspace", ActionInvocation(origin: .user)) == nil)
    }
}
