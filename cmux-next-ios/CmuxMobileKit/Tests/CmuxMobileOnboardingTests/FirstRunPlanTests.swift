#if os(iOS)
import CmuxMobileDesign
import Foundation
import Testing
@testable import CmuxMobileOnboarding

/// The first-run plan: the greeting and the intro open setup whenever setup asks anything, and
/// the last question ends it on Home (Aziz 2026-11-28: "Start your first agent"
/// was redundant and is gone); a returning account with everything settled
/// sees no setup.
@Suite struct FirstRunPlanTests {
    @Test func aNewAccountGetsTheWholeFlow() {
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true)
            == [.hello, .intro, .team, .pairMac, .notifications])
    }

    @Test func onlyWhatIsUnsettledIsAsked() {
        #expect(SetupFlow.plan(teamCount: 1, macReady: false, asksNotifications: false) == [.hello, .intro, .pairMac])
        #expect(SetupFlow.plan(teamCount: 2, macReady: true, asksNotifications: false) == [.hello, .intro, .team])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true) == [.hello, .intro, .notifications])
    }

    @Test func aBuildThatSellsPlansShowsThemLastButNeverAlone() {
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, sellsPlans: true)
            == [.hello, .intro, .team, .pairMac, .notifications, .plan])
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
        #expect(SetupFlow.step(after: .hello, in: plan) == .intro)
        #expect(SetupFlow.step(after: .intro, in: plan) == .notifications)
        #expect(SetupFlow.step(after: .notifications, in: plan) == nil)
        #expect(SetupFlow.step(after: .pairMac, in: [.intro, .pairMac]) == nil)
    }

    @Test func aCapturedPageHasThePagesBeforeItOnTheStack() {
        let all = SetupFlow.captureSteps(sellsPlans: true, permissions: false)
        #expect(all == [.hello, .intro, .team, .pairMac, .notifications, .plan])
        #expect(SetupFlow.path(to: .hello, in: all) == [])
        #expect(SetupFlow.path(to: .intro, in: all) == [.intro])
        #expect(SetupFlow.path(to: .plan, in: all) == [.intro, .team, .pairMac, .notifications, .plan])
        #expect(SetupFlow.path(to: .pairMac, in: [.intro, .pairMac]) == [.pairMac])
        #expect(SetupFlow.path(to: .team, in: [.intro, .pairMac]) == [])
        // The permissions page (T14 prototype) only with its switch on, after Connect your Mac.
        let withPermissions = SetupFlow.captureSteps(sellsPlans: false, permissions: true)
        #expect(withPermissions == [.hello, .intro, .team, .pairMac, .permissions, .notifications])
        #expect(SetupFlow.path(to: .permissions, in: withPermissions) == [.intro, .team, .pairMac, .permissions])
    }

    /// The permissions page (T14 prototype, `devswitch.onboarding.permissions`): off, setup is as it was; on, the
    /// page follows Connect your Mac and takes the notifications page's place, except Minimal, which asks only
    /// for folders and leaves setup's notifications page after it.
    @Test func thePermissionsSwitchOffLeavesSetupAsItWas() {
        for (teams, ready, asks, sells) in [(0, false, true, false), (1, false, false, true), (2, true, true, true), (1, true, false, false)] {
            #expect(SetupFlow.plan(teamCount: teams, macReady: ready, asksNotifications: asks, sellsPlans: sells, permissions: nil)
                == SetupFlow.plan(teamCount: teams, macReady: ready, asksNotifications: asks, sellsPlans: sells))
        }
    }

    @Test func thePermissionsPageFollowsConnectYourMacInPlaceOfNotifications() {
        for variant in [PermissionsOnboardingVariant.checklist, .cards, .recommended] {
            #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, permissions: variant)
                == [.hello, .intro, .team, .pairMac, .permissions])
            #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true, sellsPlans: true, permissions: variant)
                == [.hello, .intro, .permissions, .plan])
            #expect(SetupFlow.plan(teamCount: 1, macReady: false, asksNotifications: false, permissions: variant)
                == [.hello, .intro, .pairMac, .permissions])
        }
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, permissions: .minimal)
            == [.hello, .intro, .team, .pairMac, .permissions, .notifications])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, permissions: .minimal).isEmpty)
    }

    /// Never on its own: an account with nothing else to ask still sees no setup.
    @Test func thePermissionsPageAloneIsNoSetup() {
        for variant in PermissionsOnboardingVariant.allCases {
            #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, permissions: variant).isEmpty)
        }
    }

    /// The progress bar counts every planned page but the greeting; Create your team stands where
    /// the space choice it was pushed from does.
    @Test func theProgressBarCountsThePagesAfterTheGreeting() {
        let plan = SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true)
        #expect(SetupFlow.progress(of: .hello, in: plan) == nil)
        #expect(SetupFlow.progress(of: .intro, in: plan).map { [$0.index, $0.count] } == [0, 4])
        #expect(SetupFlow.progress(of: .team, in: plan).map { [$0.index, $0.count] } == [1, 4])
        #expect(SetupFlow.progress(of: .createTeam, in: plan).map { [$0.index, $0.count] } == [1, 4])
        #expect(SetupFlow.progress(of: .notifications, in: plan).map { [$0.index, $0.count] } == [3, 4])
        // A page the plan dropped after the team list loaded counts nowhere.
        #expect(SetupFlow.progress(of: .pairMac, in: [.hello, .intro, .team]) == nil)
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

/// The greeting: the time of day and the person's first name, never an email.
@Suite struct HelloGreetingTests {
    private func at(_ hour: Int, _ name: String?) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: hour))!
        return HelloGreeting(date: date, name: name, calendar: calendar).text
    }

    @Test func greetsByTheTimeOfDay() {
        #expect(at(9, "Aziz Albahar") == "Good morning, Aziz.")
        #expect(at(13, "Aziz Albahar") == "Good afternoon, Aziz.")
        #expect(at(19, "Aziz Albahar") == "Good evening, Aziz.")
        #expect(at(23, "Aziz Albahar") == "Up late, Aziz?")
        #expect(at(3, nil) == "Up late?")
    }

    @Test func anEmailOrEmptyNameIsNoName() {
        #expect(HelloGreeting.firstName("someone@example.com") == nil)
        #expect(HelloGreeting.firstName("  ") == nil)
        #expect(HelloGreeting.firstName("cmux user") == nil)
        #expect(HelloGreeting.firstName("Lawrence") == "Lawrence")
        #expect(at(9, "someone@example.com") == "Good morning.")
    }

    /// The whole line types in under a second and a half, and Reduce Motion shows it all at once.
    @Test func typesQuicklyAndCompletely() {
        let text = "Good afternoon, Aziz."
        #expect(HelloGreeting.typedCount(text, at: 0) == 0)
        #expect(HelloGreeting.typedCount(text, at: HelloGreeting.typingEnd(text)) == text.count)
        #expect(HelloGreeting.typedCount(text, at: .infinity) == text.count)
        #expect(HelloGreeting.typingEnd(text) < 1.5)
        #expect(HelloGreeting.cursorOn(text, at: .infinity))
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
