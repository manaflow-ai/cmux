#if os(iOS)
import CmuxMobileDesign
import Testing
@testable import CmuxMobileOnboarding

/// The first-run plan: the intro opens setup whenever setup asks anything, and
/// the last question ends it on Home (Aziz 2026-11-28: "Start your first agent"
/// was redundant and is gone); a returning account with everything settled
/// sees no setup.
@Suite struct FirstRunPlanTests {
    @Test func aNewAccountGetsTheWholeFlow() {
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true)
            == [.intro, .team, .pairMac, .notifications])
    }

    @Test func onlyWhatIsUnsettledIsAsked() {
        #expect(SetupFlow.plan(teamCount: 1, macReady: false, asksNotifications: false) == [.intro, .pairMac])
        #expect(SetupFlow.plan(teamCount: 2, macReady: true, asksNotifications: false) == [.intro, .team])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true) == [.intro, .notifications])
    }

    @Test func aBuildThatSellsPlansShowsThemLastButNeverAlone() {
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, sellsPlans: true)
            == [.intro, .team, .pairMac, .notifications, .plan])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, sellsPlans: true).isEmpty)
        let plan = SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true, sellsPlans: true)
        #expect(SetupFlow.step(after: .notifications, in: plan) == .plan)
        #expect(SetupFlow.step(after: .plan, in: plan) == nil)
    }

    @Test func nothingToAskMeansNoSetup() {
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false).isEmpty)
    }

    @Test func theIntroLeadsToTheFirstPlannedPageAndTheLastOneEndsSetup() {
        let plan = SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true)
        #expect(SetupFlow.step(after: .intro, in: plan) == .notifications)
        #expect(SetupFlow.step(after: .notifications, in: plan) == nil)
        #expect(SetupFlow.step(after: .pairMac, in: [.intro, .pairMac]) == nil)
    }

    @Test func aCapturedPageHasThePagesBeforeItOnTheStack() {
        let all = SetupFlow.order.filter { $0 != .createTeam }
        #expect(SetupFlow.path(to: .intro, in: all) == [])
        #expect(SetupFlow.path(to: .plan, in: all) == [.team, .pairMac, .notifications, .plan])
        #expect(SetupFlow.path(to: .pairMac, in: [.intro, .pairMac]) == [.pairMac])
        #expect(SetupFlow.path(to: .team, in: [.intro, .pairMac]) == [])
    }

    @Test func everyStepNameRoundTrips() {
        for step in SetupFlow.Step.allCases { #expect(SetupFlow.Step(rawValue: step.rawValue) == step) }
    }
}

/// Connect your Mac waits until a Mac in the chosen space allows this iPhone
/// (Aziz 2026-11-28: "ensure that the phone is approved ... so that the user can
/// be ready to use the app after onboarding").
@Suite struct MacApprovalTests {
    @Test func setupGoesOnOnlyOnceAMacAllowsThePhone() {
        #expect(!MacApproval.anyAllowed([]))
        #expect(!MacApproval.anyAllowed([
            MacApproval(id: "a", name: "Studio", state: .connecting),
            MacApproval(id: "b", name: "MacBook Pro", state: .asking),
            MacApproval(id: "c", name: "mini", state: .refused),
            MacApproval(id: "d", name: "iMac", state: .unreachable),
            MacApproval(id: "e", name: "Mac Pro", state: .failed("The Mac didn't answer in time.", canRetry: true)),
            MacApproval(id: "f", name: "Mac mini", state: .signedOut),
        ]))
        #expect(MacApproval.anyAllowed([
            MacApproval(id: "a", name: "Studio", state: .asking),
            MacApproval(id: "b", name: "MacBook Pro", state: .allowed),
        ]))
    }

    @Test func theReadyMacIsListedFirstAndARefusalLast() {
        let states: [MacApproval.State] = [.refused, .connecting, .allowed, .asking]
        let sorted = states.map { MacApproval(id: "\($0)", name: "Mac", state: $0) }.sorted { $0.rank < $1.rank }.map(\.state)
        #expect(sorted == [.allowed, .asking, .connecting, .refused])
        // A Mac the phone can't reach, or whose pairing failed, needs the person as a refusal does.
        #expect(MacApproval(id: "u", name: "Mac", state: .unreachable).rank == MacApproval(id: "r", name: "Mac", state: .refused).rank)
        #expect(MacApproval(id: "f", name: "Mac", state: .failed("x", canRetry: true)).rank == MacApproval(id: "r", name: "Mac", state: .refused).rank)
        #expect(MacApproval(id: "s", name: "Mac", state: .signedOut).rank == MacApproval(id: "r", name: "Mac", state: .refused).rank)
    }

    /// Each row's accessibility id names its state without the failure text (UI tests and rigs find
    /// `connect-mac.mac.allowed`; a reason must not leak into an identifier).
    @Test func eachStateHasAPlainKey() {
        let states: [MacApproval.State] = [.connecting, .asking, .refused, .unreachable, .signedOut,
                                           .failed("The Mac's key changed.", canRetry: false), .allowed]
        #expect(states.map(\.key) == ["connecting", "asking", "refused", "unreachable", "signed-out", "failed", "allowed"])
    }

    @Test func theButtonIsContinueOnlyWhenAMacIsReady() {
        let asking = [MacApproval(id: "a", name: "Studio", state: .asking)]
        #expect(PairMacCallToAction(macReady: MacApproval.anyAllowed(asking)).title == "Not now")
        let allowed = [MacApproval(id: "a", name: "Studio", state: .allowed)]
        #expect(PairMacCallToAction(macReady: MacApproval.anyAllowed(allowed)).title == "Continue")
    }
}

/// The intro's strip: four pages, each with its own screenshot in the module's catalog.
@Suite struct IntroTourTests {
    @Test func fourPagesWithDistinctIDsAndImages() {
        let pages = IntroTourPage.all
        #expect(pages.map(\.id) == ["terminal", "agent", "chief", "browser"])
        #expect(Set(pages.map(\.image)).count == pages.count)
    }

    @Test func everyScreenshotIsInTheAssetCatalog() {
        for page in IntroTourPage.all {
            #expect(page.hasImage, "missing \(page.image)")
        }
    }

    /// Continue moves page by page and leaves from the last one, where Skip hides (Aziz 2026-12-01).
    @Test func continueMovesToTheNextPageUntilTheLast() {
        #expect(IntroTourPage.page(after: "terminal")?.id == "agent")
        #expect(IntroTourPage.page(after: "agent")?.id == "chief")
        #expect(IntroTourPage.page(after: "chief")?.id == "browser")
        #expect(IntroTourPage.page(after: "browser") == nil)
        #expect(IntroTourPage.page(after: nil) == nil)
        #expect(IntroTourPage.page(after: "unknown") == nil)
    }

    /// One line shows under each screenshot; VoiceOver hears the page's name before it.
    @Test func voiceOverHearsThePageNameWithItsLine() {
        let terminal = IntroTourPage.all[0]
        #expect(terminal.spoken == "Your terminals. Type, scroll back, stop a process.")
    }
}
#endif
