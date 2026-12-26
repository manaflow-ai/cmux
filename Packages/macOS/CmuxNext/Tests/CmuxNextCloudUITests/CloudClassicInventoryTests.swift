import CmuxNextActions
@testable import CmuxNextCloudUI
import Foundation
import Testing

@MainActor @Suite struct CloudClassicInventoryTests {
    @Test func onlyClassicPaidPlansIncludeCloud() {
        for id in ["go", "plus", "pro", "max", "team"] {
            #expect(ClassicPlan(subscriptionPlanId: id, teamPlanId: "free").includesCloud)
            #expect(ClassicPlan(subscriptionPlanId: "free", teamPlanId: id).includesCloud)
        }
        for id in ["free", "founders", "next_plus", "next_pro", "next_max", "unknown", ""] {
            #expect(!ClassicPlan(subscriptionPlanId: id, teamPlanId: "free").includesCloud)
        }
        #expect(!ClassicPlan().includesCloud)
    }

    /// cmux.com's own reply decides, so NEXT Cloud refusing the build (production, a dev build) hides nothing.
    @Test func thePlanIsReadFromClassicsBillingReply() async throws {
        let reply = Data(#"{"authenticated":true,"planId":"pro","subscriptionPlanId":"pro","teamPlanId":"free","isPro":true,"user":null}"#.utf8)
        #expect(try await ClassicPlan.read(reply) == ClassicPlan(subscriptionPlanId: "pro", teamPlanId: "free"))
        // A Founders account is `planId: pro` to old clients; its exact plan has no Cloud v1.
        let founders = Data(#"{"planId":"pro","subscriptionPlanId":"founders","teamPlanId":"free"}"#.utf8)
        #expect(try await !ClassicPlan.read(founders).includesCloud)
    }

    @Test func aPaidPlanShowsCloudAndLosingItHidesIt() {
        let inventory = CloudClassicAppWiring()
        inventory.apply(ClassicPlan(subscriptionPlanId: "pro"), account: "user|team")
        #expect(inventory.isClassicEntitled && inventory.keeps("newCloudMachine"))
        inventory.apply(ClassicPlan(subscriptionPlanId: "free", teamPlanId: "free"), account: "user|team")
        #expect(!inventory.isClassicEntitled && !inventory.keeps("newCloudMachine"))
    }

    /// A launch whose first team read failed: the pane named no team, and Refresh never asked again.
    @Test func readingTheMachinesReadsTheTeamsAgain() {
        let inventory = CloudClassicAppWiring()
        var reads = 0
        inventory.readTeams = { reads += 1 }
        inventory.reload()
        #expect(reads == 0) // no paid Classic plan, no pane
        inventory.apply(ClassicPlan(subscriptionPlanId: "pro"), account: "user|team")
        inventory.reload()
        #expect(reads == 2)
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

    /// Without a paid Classic plan the keys stay NEXT Cloud's: this controller takes no run.
    @Test func anAccountWithoutClassicTakesNoRun() {
        let controller = ClassicCloudController(inventory: CloudClassicAppWiring(), host: .init(
            window: { nil }, currentMachine: { nil }, show: { _ in }, createWorkspace: { _ in "" }, errorText: { "\($0)" }, nextCloudOpen: { false }))
        #expect(controller.effect("newCloudMachine", ActionInvocation(origin: .user)) == nil)
        #expect(controller.effect("newCloudWorkspace", ActionInvocation(origin: .user)) == nil)
    }
}
