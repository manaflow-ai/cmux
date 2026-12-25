#if os(iOS)
import Testing
@testable import CmuxMobileOnboarding

/// Setup's plan is fixed once the team list loads, which can be after the
/// user has left a page it drops. The fleet's iOS push probe tapped Connect
/// your Mac's button on such a page, and setup ended there: the notifications
/// step never showed, so the phone was never asked and never registered for
/// push.
@Suite struct SetupStepOrderTests {
    @Test func followsThePlan() {
        let plan: [SetupFlow.Step] = [.team, .pairMac, .notifications]
        #expect(SetupFlow.step(after: .team, in: plan) == .pairMac)
        #expect(SetupFlow.step(after: .pairMac, in: plan) == .notifications)
        #expect(SetupFlow.step(after: .notifications, in: plan) == nil)
        #expect(SetupFlow.step(after: .createTeam, in: plan) == .pairMac)
    }

    /// The permissions page sits between Connect your Mac and notifications (Minimal keeps both).
    @Test func thePermissionsPageLeadsOnInOrder() {
        let minimal: [SetupFlow.Step] = [.intro, .team, .pairMac, .permissions, .notifications]
        #expect(SetupFlow.step(after: .pairMac, in: minimal) == .permissions)
        #expect(SetupFlow.step(after: .permissions, in: minimal) == .notifications)
        #expect(SetupFlow.step(after: .permissions, in: [.intro, .permissions]) == nil)
        #expect(SetupFlow.step(after: .permissions, in: [.intro, .permissions, .plan]) == .plan)
        // Connect your Mac dropped once the team list loaded: it still leads to the permissions page.
        #expect(SetupFlow.step(after: .pairMac, in: [.intro, .team, .permissions]) == .permissions)
    }

    @Test func aPageThePlanDroppedStillLeadsOn() {
        #expect(SetupFlow.step(after: .pairMac, in: [.team, .notifications]) == .notifications)
        #expect(SetupFlow.step(after: .team, in: [.notifications]) == .notifications)
        #expect(SetupFlow.step(after: .pairMac, in: [.team]) == nil)
        #expect(SetupFlow.step(after: .pairMac, in: []) == nil)
    }

    /// The diagnostics page comes after the last question and before the plans page; a plan that dropped an earlier
    /// page still reaches it.
    @Test func theDiagnosticsPageLeadsOnInOrder() {
        let plan: [SetupFlow.Step] = [.intro, .team, .pairMac, .notifications, .diagnostics, .plan]
        #expect(SetupFlow.step(after: .notifications, in: plan) == .diagnostics)
        #expect(SetupFlow.step(after: .diagnostics, in: plan) == .plan)
        #expect(SetupFlow.step(after: .diagnostics, in: [.intro, .notifications, .diagnostics]) == nil)
        #expect(SetupFlow.step(after: .pairMac, in: [.intro, .team, .diagnostics]) == .diagnostics)
        #expect(SetupFlow.progress(of: .diagnostics, in: plan)?.index == 4)
    }
}
#endif
