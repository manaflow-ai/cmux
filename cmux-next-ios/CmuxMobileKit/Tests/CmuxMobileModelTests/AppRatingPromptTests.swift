// test-category: guard why=ensures inline App Store rating prompt enforces earned-trust thresholds, permanent rated suppression, long cooldowns, deduplication, and disk persistence
import Foundation
import Testing
@testable import CmuxMobileModel

@MainActor
@Suite(.serialized)
struct AppRatingPromptTests {
    private static let day: TimeInterval = 86_400
    private static let start = Date(timeIntervalSince1970: 1_796_000_000)

    private func tempStateURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "cmux-rating-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "state.json")
    }

    @Test func waitsForInstallAgeAndMinimumQualifyingResponses() {
        var now = Self.start
        let store = AppRatingPromptStore(url: tempStateURL(), policy: .standard, clock: { now }, mode: { .auto })
        store.noteAppSeen()

        // Day 0: even 5 responses are too early (install age < 3 days).
        for i in 1...5 {
            let shown = store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)")
            #expect(!shown)
        }
        #expect(store.state.qualifyingResponseCount == 5)
        if case .ineligible(.installTooNew) = store.currentEligibility(forSession: "s1", turnID: "t6") {
            // expected
        } else {
            Issue.record("Expected installTooNew on day 0")
        }

        // Advance past 3-day install age: next qualifying response shows inline.
        now = Self.start.addingTimeInterval(3 * Self.day + 60)
        let shown = store.recordQualifyingResponse(sessionID: "s1", turnID: "t6")
        #expect(shown)
        #expect(store.activePrompt == .init(sessionID: "s1", turnID: "t6", phase: .asking))
        #expect(store.state.shownCount == 1)
        #expect(store.state.lastShownAt == now)
    }

    @Test func waitsForFiveResponsesEvenAfterInstallAgeMet() {
        var now = Self.start
        let store = AppRatingPromptStore(url: tempStateURL(), policy: .standard, clock: { now }, mode: { .auto })
        store.noteAppSeen()

        now = Self.start.addingTimeInterval(10 * Self.day)
        for i in 1...4 {
            #expect(!store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)"))
        }
        #expect(store.currentEligibility(forSession: "s1", turnID: "t5") == .ineligible(.notEnoughResponses(have: 4, need: 5)))

        // 5th response unlocks it.
        #expect(store.recordQualifyingResponse(sessionID: "s1", turnID: "t5"))
        #expect(store.activePrompt?.turnID == "t5")
    }

    @Test func neverShowsAgainAfterUserRequestsReview() {
        var now = Self.start
        let url = tempStateURL()
        let store = AppRatingPromptStore(url: url, policy: .standard, clock: { now }, mode: { .auto })
        store.noteAppSeen()

        now = Self.start.addingTimeInterval(5 * Self.day)
        for i in 1...5 { _ = store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)") }
        #expect(store.activePrompt?.turnID == "t5")

        // User taps "Rate cmux".
        store.userRequestedReview(sessionID: "s1", turnID: "t5")
        #expect(store.state.hasRated)
        #expect(store.state.ratedReason == .requestedReview)
        #expect(store.activePrompt?.phase == .thanked)

        // Even 10 years later, after relaunch, with 50 new responses and even in `.always` debug mode: never again.
        now = Self.start.addingTimeInterval(3650 * Self.day)
        let relaunched = AppRatingPromptStore(url: url, policy: .standard, clock: { now }, mode: { .always })
        #expect(relaunched.state.hasRated)
        for i in 1...20 {
            #expect(!relaunched.recordQualifyingResponse(sessionID: "s2", turnID: "later-\(i)"))
        }
        #expect(relaunched.currentEligibility(forSession: "s2", turnID: "later-21") == .ineligible(.alreadyRated))
        #expect(relaunched.activePrompt == nil)
    }

    @Test func neverShowsAgainAfterUserConfirmsAlreadyRatedOrRatesFromSettings() {
        var now = Self.start
        let urlA = tempStateURL()
        let storeA = AppRatingPromptStore(url: urlA, policy: .standard, clock: { now }, mode: { .auto })
        storeA.noteAppSeen()
        now = Self.start.addingTimeInterval(5 * Self.day)
        for i in 1...5 { _ = storeA.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)") }

        storeA.userConfirmedAlreadyRated(sessionID: "s1", turnID: "t5")
        #expect(storeA.activePrompt == nil)
        #expect(storeA.state.hasRated)
        #expect(storeA.state.ratedReason == .alreadyRated)

        now = Self.start.addingTimeInterval(500 * Self.day)
        let relaunchedA = AppRatingPromptStore(url: urlA, policy: .standard, clock: { now }, mode: { .auto })
        for i in 1...15 {
            #expect(!relaunchedA.recordQualifyingResponse(sessionID: "s1", turnID: "after-\(i)"))
        }
        #expect(relaunchedA.currentEligibility(forSession: "s1", turnID: "after-16") == .ineligible(.alreadyRated))

        // Rating from Settings → Help also permanently suppresses inline prompts.
        let urlB = tempStateURL()
        let storeB = AppRatingPromptStore(url: urlB, policy: .standard, clock: { now }, mode: { .auto })
        storeB.markRatedFromSettings()
        #expect(storeB.state.hasRated)
        #expect(storeB.state.ratedReason == .settingsAction)
        #expect(storeB.currentEligibility(forSession: "s1", turnID: "t1") == .ineligible(.alreadyRated))
    }

    @Test func showingOnceEnforcesLongCooldownEvenWhenIgnored() {
        var now = Self.start
        let url = tempStateURL()
        let store = AppRatingPromptStore(url: url, policy: .standard, clock: { now }, mode: { .auto })
        store.noteAppSeen()

        now = Self.start.addingTimeInterval(4 * Self.day)
        for i in 1...5 { _ = store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)") }
        #expect(store.activePrompt?.turnID == "t5")
        #expect(store.state.shownCount == 1)

        // User ignores the prompt and simply sends a new turn (no tap on Not now / Rate / Already rated).
        store.clearActivePromptIfSuperseded(sessionID: "s1", latestTurnID: "t6")
        #expect(store.activePrompt == nil)

        // Day 60 (mid-cooldown) with 12 new responses: still blocked by 120-day cooldown.
        now = Self.start.addingTimeInterval(64 * Self.day)
        for i in 6...17 {
            #expect(!store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)"))
        }
        if case .ineligible(.inCooldown(let remaining)) = store.currentEligibility(forSession: "s1", turnID: "t18") {
            #expect(remaining > 59 * Self.day)
        } else {
            Issue.record("Expected inCooldown on day 60 after first show")
        }

        // Day 119 after first show: still in cooldown.
        now = Self.start.addingTimeInterval(123 * Self.day)
        #expect(!store.recordQualifyingResponse(sessionID: "s1", turnID: "t18"))

        // Day 120 after first show (with >= 10 responses already accumulated): eligible for 2nd show!
        now = Self.start.addingTimeInterval(124 * Self.day + 60)
        #expect(store.recordQualifyingResponse(sessionID: "s1", turnID: "t19"))
        #expect(store.state.shownCount == 2)
        #expect(store.activePrompt?.turnID == "t19")

        // User dismisses ("Not now") on the 2nd show -> enters 180-day subsequent cooldown.
        store.userDismissed(sessionID: "s1", turnID: "t19")
        #expect(store.activePrompt == nil)

        // 150 days later with 12 responses: still blocked because 2nd cooldown is 180 days!
        now = now.addingTimeInterval(150 * Self.day)
        for i in 20...31 {
            #expect(!store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)"))
        }
        if case .ineligible(.inCooldown) = store.currentEligibility(forSession: "s1", turnID: "t32") {
            // expected
        } else {
            Issue.record("Expected 180-day subsequent cooldown after second show")
        }

        // 181 days later: eligible again (persisted across relaunch).
        now = now.addingTimeInterval(31 * Self.day)
        let relaunched = AppRatingPromptStore(url: url, policy: .standard, clock: { now }, mode: { .auto })
        #expect(relaunched.recordQualifyingResponse(sessionID: "s1", turnID: "t32"))
        #expect(relaunched.state.shownCount == 3)
    }

    @Test func requiresFreshResponsesAfterCooldownBeforeShowingAgain() {
        var now = Self.start
        let store = AppRatingPromptStore(url: tempStateURL(), policy: .standard, clock: { now }, mode: { .auto })
        store.noteAppSeen()

        now = Self.start.addingTimeInterval(4 * Self.day)
        for i in 1...5 { _ = store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)") }
        store.userDismissed(sessionID: "s1", turnID: "t5")

        // Jump 130 days forward without any responses in between: don't ambush on the 1st turn back.
        now = now.addingTimeInterval(130 * Self.day)
        for i in 1...9 {
            #expect(!store.recordQualifyingResponse(sessionID: "s1", turnID: "back-\(i)"))
        }
        #expect(store.currentEligibility(forSession: "s1", turnID: "back-10") == .ineligible(.notEnoughResponsesSinceShow(have: 9, need: 10)))

        // 10th new response after cooldown unlocks it.
        #expect(store.recordQualifyingResponse(sessionID: "s1", turnID: "back-10"))
    }

    @Test func deduplicatesSameTurnAndBlocksSecondSimultaneousSession() {
        var now = Self.start
        let store = AppRatingPromptStore(url: tempStateURL(), policy: .standard, clock: { now }, mode: { .auto })
        store.noteAppSeen()
        now = Self.start.addingTimeInterval(5 * Self.day)

        // Same turn recorded 5 times only counts once.
        for _ in 1...5 {
            #expect(!store.recordQualifyingResponse(sessionID: "s1", turnID: "dup"))
        }
        #expect(store.state.qualifyingResponseCount == 1)

        for i in 2...5 {
            _ = store.recordQualifyingResponse(sessionID: "s1", turnID: "t\(i)")
        }
        #expect(store.activePrompt?.sessionID == "s1")
        #expect(store.activePrompt?.turnID == "t5")

        // While active in s1, another session s2 cannot steal it.
        #expect(store.currentEligibility(forSession: "s2", turnID: "other-1") == .ineligible(.activePromptElsewhere))
        #expect(!store.recordQualifyingResponse(sessionID: "s2", turnID: "other-1"))
    }

    @Test func devSwitchCatalogAndReleaseIsolationWorkAsExpected() throws {
        let entry = try #require(DevSwitches.named(AppRatingPromptMode.switchName))
        #expect(entry.defaultValue == "auto")
        #expect(entry.options.map(\.value).sorted() == ["always", "auto", "off"])

        // Release builds always resolve to `.auto` regardless of UserDefaults contents.
        for stored in [nil, "auto", "always", "off", "bogus"] as [String?] {
            #expect(AppRatingPromptMode.resolve(stored: stored, readsDevSwitch: false) == .auto)
        }
        // DEBUG builds honor the switch.
        #expect(AppRatingPromptMode.resolve(stored: "always", readsDevSwitch: true) == .always)
        #expect(AppRatingPromptMode.resolve(stored: "off", readsDevSwitch: true) == .off)
        #expect(AppRatingPromptMode.resolve(stored: nil, readsDevSwitch: true) == .auto)
    }
}
