#if os(iOS)
import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileOnboarding

/// Setup's Share diagnostics question: where it sits in the plan, that only an answer stores a choice, and
/// that its words exist in every language the app ships.
@Suite struct DiagnosticsStepTests {
    @Test func theQuestionFollowsSetupsOwnPagesAndComesBeforeThePlans() {
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, asksDiagnostics: true)
            == [.intro, .team, .pairMac, .notifications, .diagnostics])
        #expect(SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, sellsPlans: true, asksDiagnostics: true)
            == [.intro, .team, .pairMac, .notifications, .diagnostics, .plan])
        #expect(SetupFlow.plan(teamCount: 1, macReady: false, asksNotifications: false, asksDiagnostics: true)
            == [.intro, .pairMac, .diagnostics])
        // With the permissions page (it can take the notifications page's place), still after them.
        let checklist = SetupFlow.plan(teamCount: 1, macReady: false, asksNotifications: true,
                                       permissions: .checklist, asksDiagnostics: true)
        #expect(checklist.last == .diagnostics)
        #expect(checklist.contains(.permissions))
    }

    /// Onboarding only: an account with nothing else to set up (setup done before an update, or a returning
    /// account) is never stopped for the question.
    @Test func theQuestionIsNeverAskedOnItsOwn() {
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, asksDiagnostics: true).isEmpty)
        #expect(SetupFlow.plan(teamCount: 1, macReady: true, asksNotifications: false, sellsPlans: true, asksDiagnostics: true).isEmpty)
    }

    /// Staff, cmux INTERNAL, development builds and anyone with a stored choice: the plan is as it was.
    @Test func notAskingLeavesSetupAsItWas() {
        for (teams, ready, asks, sells) in [(0, false, true, false), (1, false, false, true), (2, true, true, true), (1, true, false, false)] {
            #expect(SetupFlow.plan(teamCount: teams, macReady: ready, asksNotifications: asks, sellsPlans: sells, asksDiagnostics: false)
                == SetupFlow.plan(teamCount: teams, macReady: ready, asksNotifications: asks, sellsPlans: sells))
            #expect(!SetupFlow.plan(teamCount: teams, macReady: ready, asksNotifications: asks, sellsPlans: sells).contains(.diagnostics))
        }
    }

    @Test func theQuestionLeadsOnInOrder() {
        let plan: [SetupFlow.Step] = [.intro, .team, .pairMac, .notifications, .diagnostics, .plan]
        #expect(SetupFlow.step(after: .notifications, in: plan) == .diagnostics)
        #expect(SetupFlow.step(after: .diagnostics, in: plan) == .plan)
        #expect(SetupFlow.step(after: .diagnostics, in: [.intro, .pairMac, .diagnostics]) == nil)
        // A page the final plan dropped still leads to the question.
        #expect(SetupFlow.step(after: .pairMac, in: [.intro, .team, .diagnostics]) == .diagnostics)
        #expect(SetupFlow.path(to: .diagnostics, in: plan) == [.team, .pairMac, .notifications, .diagnostics])
    }

    /// The question is a planned page: setup's progress bar counts it.
    @Test func theProgressBarCountsTheQuestion() {
        let plan = SetupFlow.plan(teamCount: 0, macReady: false, asksNotifications: true, asksDiagnostics: true)
        #expect(SetupFlow.progress(of: .diagnostics, in: plan).map { [$0.index, $0.count] } == [4, 5])
        #expect(SetupFlow.progress(of: .diagnostics, in: [.intro, .team]) == nil)
    }

    @Test func aCaptureShowsThePageOnlyWhenAskedFor() {
        #expect(!SetupFlow.captureSteps(sellsPlans: true, permissions: true).contains(.diagnostics))
        #expect(SetupFlow.captureSteps(sellsPlans: true, permissions: false, diagnostics: true)
            == [.intro, .team, .pairMac, .notifications, .diagnostics, .plan])
    }

    /// Nothing is stored until an answer; each answer is stored as itself and read back by the preference
    /// the uplink, crash reporting and Settings' switch read.
    @Test func onlyAnAnswerStoresAChoice() throws {
        let suite = "DiagnosticsStepTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Reading the page's words stores nothing.
        #expect(DiagnosticsOptInCopy.facts.map(\.id) == ["sent", "location", "excluded"])
        #expect(TelemetryPreference.userChoice(defaults) == nil)
        DiagnosticsStep.store(shares: true, defaults: defaults)
        #expect(TelemetryPreference.userChoice(defaults) == true)
        #expect(TelemetryPreference.appStoreShares(defaults))
        DiagnosticsStep.store(shares: false, defaults: defaults)
        #expect(TelemetryPreference.userChoice(defaults) == false)
        #expect(!TelemetryPreference.appStoreShares(defaults))
    }

    /// The answer is announced the way Settings' switch announces it, so collection follows at once.
    @Test func anAnswerPostsThePreferenceChange() async throws {
        let suite = "DiagnosticsStepTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // At least once: other suites store choices on the same center while this runs.
        await confirmation(expectedCount: 1...) { changed in
            let token = NotificationCenter.default.addObserver(forName: TelemetryPreference.didChange, object: nil, queue: nil) { _ in changed() }
            DiagnosticsStep.store(shares: false, defaults: defaults)
            NotificationCenter.default.removeObserver(token)
        }
    }

    private static let keys = [
        "onboarding.diagnostics.title", "onboarding.diagnostics.detail", "onboarding.diagnostics.sent.title",
        "onboarding.diagnostics.sent.detail", "onboarding.diagnostics.location.title", "onboarding.diagnostics.location.detail",
        "onboarding.diagnostics.excluded.title", "onboarding.diagnostics.excluded.detail", "onboarding.diagnostics.settings",
        "onboarding.diagnostics.policy", "onboarding.diagnostics.accept", "onboarding.diagnostics.decline",
    ]

    /// Every string of the page, in each of the app's nine languages; none falls back to its key.
    @Test(arguments: ["en", "de", "fr", "ar", "es", "zh-Hant", "zh-Hans", "ko", "ja"])
    func everyStringIsTranslated(language: String) throws {
        let path = try #require(DiagnosticsOptInCopy.bundle.path(forResource: language, ofType: "lproj"), "no \(language) strings")
        let bundle = try #require(Bundle(path: path))
        let english = try #require(DiagnosticsOptInCopy.bundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        for key in Self.keys {
            let value = bundle.localizedString(forKey: key, value: "\u{0}", table: nil)
            #expect(value != "\u{0}" && !value.isEmpty, "\(language) has no \(key)")
            if language != "en" {
                #expect(value != english.localizedString(forKey: key, value: nil, table: nil), "\(language) \(key) is the English text")
            }
        }
    }

    /// The page says what is sent, names the IP-derived location and points to Settings (English source).
    @Test func theEnglishCopySaysWhatIsSent() throws {
        let english = try #require(DiagnosticsOptInCopy.bundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let sent = english.localizedString(forKey: "onboarding.diagnostics.sent.detail", value: nil, table: nil)
        for word in ["Usage", "performance", "crash", "connection"] { #expect(sent.contains(word)) }
        let location = english.localizedString(forKey: "onboarding.diagnostics.location.detail", value: nil, table: nil)
        #expect(location.contains("IP address") && location.contains("approximate location"))
        #expect(english.localizedString(forKey: "onboarding.diagnostics.settings", value: nil, table: nil).contains("Settings"))
        #expect(DiagnosticsOptInCopy.policyURL?.absoluteString == "https://cmux.com/privacy-policy")
    }
}
#endif
