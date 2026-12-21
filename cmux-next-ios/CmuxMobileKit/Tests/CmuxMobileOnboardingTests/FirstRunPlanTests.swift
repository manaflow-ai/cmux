#if os(iOS)
import CmuxMobileDesign
import CoreGraphics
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
        let all = SetupFlow.captureSteps(sellsPlans: true, permissions: false)
        #expect(all == [.intro, .team, .pairMac, .notifications, .plan])
        #expect(SetupFlow.path(to: .intro, in: all) == [])
        #expect(SetupFlow.path(to: .plan, in: all) == [.team, .pairMac, .notifications, .plan])
        #expect(SetupFlow.path(to: .pairMac, in: [.intro, .pairMac]) == [.pairMac])
        #expect(SetupFlow.path(to: .team, in: [.intro, .pairMac]) == [])
        // The permissions page (T14 prototype) only with its switch on, after Connect your Mac.
        let withPermissions = SetupFlow.captureSteps(sellsPlans: false, permissions: true)
        #expect(withPermissions == [.intro, .team, .pairMac, .permissions, .notifications])
        #expect(SetupFlow.path(to: .permissions, in: withPermissions) == [.team, .pairMac, .permissions])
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
                == [.intro, .team, .pairMac, .permissions])
            #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true, sellsPlans: true, permissions: variant)
                == [.intro, .permissions, .plan])
            #expect(SetupFlow.plan(teamCount: 1, macReady: false, asksNotifications: false, permissions: variant)
                == [.intro, .pairMac, .permissions])
        }
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, permissions: .minimal)
            == [.intro, .team, .pairMac, .permissions, .notifications])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, permissions: .minimal).isEmpty)
    }

    /// Never on its own: an account with nothing else to ask still sees no setup.
    @Test func thePermissionsPageAloneIsNoSetup() {
        for variant in PermissionsOnboardingVariant.allCases {
            #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, permissions: variant).isEmpty)
        }
    }

    /// The progress bar counts every planned page; Create your team stands where the space
    /// choice it was pushed from does.
    @Test func theProgressBarCountsThePlannedPages() {
        let plan = SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true)
        #expect(SetupFlow.progress(of: .intro, in: plan).map { [$0.index, $0.count] } == [0, 4])
        #expect(SetupFlow.progress(of: .team, in: plan).map { [$0.index, $0.count] } == [1, 4])
        #expect(SetupFlow.progress(of: .createTeam, in: plan).map { [$0.index, $0.count] } == [1, 4])
        #expect(SetupFlow.progress(of: .notifications, in: plan).map { [$0.index, $0.count] } == [3, 4])
        // A page the plan dropped after the team list loaded counts nowhere.
        #expect(SetupFlow.progress(of: .pairMac, in: [.intro, .team]) == nil)
    }

    @Test func everyStepNameRoundTrips() {
        for step in SetupFlow.Step.allCases { #expect(SetupFlow.Step(rawValue: step.rawValue) == step) }
    }

    /// The optional Share diagnostics page: after the other questions, before the plans page, and never on its own,
    /// so an install that finished setup before (an upgrade) or a returning account is not asked.
    @Test func theDiagnosticsPageFollowsTheQuestionsAndNeverStandsAlone() {
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, offersDiagnostics: true)
            == [.intro, .team, .pairMac, .notifications, .diagnostics])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: true, sellsPlans: true, offersDiagnostics: true)
            == [.intro, .notifications, .diagnostics, .plan])
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, offersDiagnostics: true).isEmpty)
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, sellsPlans: true, offersDiagnostics: true).isEmpty)
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, permissions: .checklist, offersDiagnostics: true)
            == [.intro, .team, .pairMac, .permissions, .diagnostics])
        // Not offered (a saved choice, the team, cmux INTERNAL, a dev build): setup as it was.
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, offersDiagnostics: false)
            == SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true))
    }

    @Test func captureStepsHaveTheDiagnosticsPageOnlyWhereOffered() {
        #expect(!SetupFlow.captureSteps(sellsPlans: true, permissions: false).contains(.diagnostics))
        let offered = SetupFlow.captureSteps(sellsPlans: true, permissions: false, diagnostics: true)
        #expect(offered == [.intro, .team, .pairMac, .notifications, .diagnostics, .plan])
        #expect(SetupFlow.path(to: .diagnostics, in: offered) == [.team, .pairMac, .notifications, .diagnostics])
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
        #expect(terminal.spoken == "Your terminals. Ghostty terminals on your phone, with smooth scrolling.")
    }

    /// The terminal and agent pages' lines (Aziz 2026-12-17).
    @Test func terminalAndAgentPagesSayWhatTheyShow() {
        #expect(String(localized: IntroTourPage.all[0].detail) == "Ghostty terminals on your phone, with smooth scrolling.")
        #expect(String(localized: IntroTourPage.all[1].detail) == "Agent chats, diff views and session artifacts in one place.")
    }

    /// Every page has its own line (Aziz 2026-12-17).
    @Test func chiefAndBrowserPagesSayWhatTheyShow() {
        #expect(String(localized: IntroTourPage.all[2].detail) == "Orchestrate your cmux experience with Chief.")
        #expect(String(localized: IntroTourPage.all[3].detail) == "Stream your browser sessions.")
    }

    /// A caption wraps balanced: 100 pt of text in an 80 pt column takes two rows, so it wraps at
    /// 50 pt, two even rows, not 80 and 20. One row stays at its own width; a tiny column is kept.
    @Test func balancedLinesWrapAtTheNarrowestWidthWithTheSameRows() {
        let rows: (CGFloat) -> CGFloat = { width in (100 / width).rounded(.up) * 20 }
        let two = BalancedLines.balancedWidth(full: 80, height: rows)
        #expect(two >= 50 && two <= 51)
        let one = BalancedLines.balancedWidth(full: 300, height: rows)
        #expect(one >= 100 && one <= 101)
        #expect(BalancedLines.balancedWidth(full: 1, height: rows) == 1)
    }
}
#endif
