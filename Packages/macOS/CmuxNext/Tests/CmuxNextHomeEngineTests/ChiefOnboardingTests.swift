import AppKit
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import CmuxNextHomeModel
import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Meet Chief: zero-friction auto-pick onboarding on the empty Chief chat.
/// Auto-picks `[claude, antigravity, codex]` in priority order using safe non-interactive health,
/// falls back to offering Particle-1 (Free) when 0 agents are connected, and never vanishes on send.
@MainActor
@Suite(.serialized) struct ChiefOnboardingTests {
    @MainActor final class FakeSettings: ChiefOnboardingSettings {
        var mode: ChiefPermissionMode = .bypass
        var modeManaged = false
        var autoRouteSubagents = false
        var failing = false
        private(set) var writes: [String] = []

        struct Refused: Error {}

        func setMode(_ mode: ChiefPermissionMode) async throws {
            writes.append("mode=\(mode.rawValue)")
            if failing { throw Refused() }
            self.mode = mode
        }

        func setAutoRouteSubagents(_ on: Bool) async throws {
            writes.append("autoRoute=\(on)")
            if failing { throw Refused() }
            autoRouteSubagents = on
        }
    }

    static func isolatedDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "cmux-chief-onboarding-\(UUID().uuidString)"
        return (UserDefaults(testSuiteName: suite) ?? .standard, suite)
    }

    @Test func aFreshInstallMeetsChiefOnceAndItEndsForGood() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!onboarding.shows)
        #expect(onboarding.begin(freshInstall: true))
        #expect(onboarding.shows && onboarding.step == .meet && onboarding.startedThisLaunch)
        onboarding.finish()
        #expect(!onboarding.shows)
        let next = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!next.begin(freshInstall: true))
        #expect(!next.shows)
    }

    @Test func markSetupCompletePersistsDoneAndUnblocksUntilEndedWithoutHidingSession() async {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(onboarding.begin(freshInstall: true))
        onboarding.markSetupComplete()
        #expect(onboarding.shows, "keeps the card visible in the active session")
        #expect(onboarding.setupSettled)
        await onboarding.untilEnded()
        #expect(defaults.string(forKey: ChiefOnboarding.stateKey) == "done")
        let nextLaunch = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!nextLaunch.shows)
    }

    @Test func thePaletteShowsItAgainInAChatWithMessages() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(onboarding.begin(freshInstall: true))
        #expect(onboarding.place(chatAt: 0, shownAt: nil, otherChiefs: 0) == .shows)
        #expect(onboarding.place(chatAt: 0, shownAt: nil, otherChiefs: 1) == .hidden)
        #expect(onboarding.place(chatAt: 1, shownAt: 0, otherChiefs: 0) == .ends)
        onboarding.finish()
        #expect(onboarding.place(chatAt: 7, shownAt: nil, otherChiefs: 2) == .hidden)

        onboarding.reopen()
        #expect(onboarding.shows && onboarding.step == .meet)
        #expect(onboarding.place(chatAt: 7, shownAt: nil, otherChiefs: 2) == .shows)
        #expect(onboarding.place(chatAt: 7, shownAt: 7, otherChiefs: 2) == .shows)
        #expect(onboarding.place(chatAt: 8, shownAt: 7, otherChiefs: 2) == .ends)
        onboarding.finish()
        #expect(onboarding.place(chatAt: 0, shownAt: nil, otherChiefs: 0) == .hidden)
    }

    @Test func aPendingOnboardingReturnsOnTheNextLaunch() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        first.begin(freshInstall: true)
        let relaunch = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(relaunch.shows && relaunch.step == .meet && relaunch.decided)
    }

    @Test func anUpgradeOrASkippedLaunchNeverStartsIt() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let upgrade = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!upgrade.begin(freshInstall: false))
        #expect(!upgrade.shows)
        let (fresh, freshSuite) = Self.isolatedDefaults()
        defer { fresh.removePersistentDomain(forName: freshSuite) }
        let skipped = ChiefOnboarding(defaults: fresh, settings: FakeSettings(), skipsOnboarding: true)
        #expect(!skipped.begin(freshInstall: true))
        #expect(!skipped.shows && !skipped.holdsWelcome)
        ChiefOnboarding(defaults: fresh, settings: FakeSettings()).begin(freshInstall: true)
        #expect(!ChiefOnboarding(defaults: fresh, settings: FakeSettings(), skipsOnboarding: true).shows)
        #expect(ChiefOnboarding(defaults: fresh, settings: FakeSettings()).shows)
    }

    @Test func autoPickPriorityOrderAndPreferredModels() {
        #expect(HomeChiefOnboardingEngine.primaryHarnessIDs == ["claude", "antigravity", "codex"])
        let catalog: JSONValue = .object([
            "harnesses": .array([
                .object(["harness": .string("claude"), "models": .array([
                    .object(["id": .string("claude-opus-5-5"), "name": .string("Claude Opus 5.5"), "efforts": .array([.string("medium"), .string("high")]), "defaultEffort": .string("high")]),
                ])]),
                .object(["harness": .string("antigravity"), "models": .array([
                    .object(["id": .string("gemini-4-neon"), "name": .string("Gemini 4 Neon"), "efforts": .array([.string("low"), .string("medium"), .string("high")]), "defaultEffort": .string("medium")]),
                ])]),
                .object(["harness": .string("codex"), "models": .array([
                    .object(["id": .string("gpt-6.2-sol"), "name": .string("GPT-6.2 Sol"), "efforts": .array([.string("low"), .string("medium"), .string("high")]), "defaultEffort": .string("medium")]),
                ])]),
            ]),
        ])

        let readyRow = { (id: String, avail: HomeChiefOnboardingEngine.Availability) in
            HomeChiefOnboardingEngine.HarnessRow(id: id, title: id, availability: avail, authSource: "ok", endpoint: "example.com")
        }

        // 1. Claude wins when all three are ready.
        let pick1 = HomeChiefOnboardingChief.resolveAutoPick(
            rows: [readyRow("claude", .ready), readyRow("antigravity", .ready), readyRow("codex", .ready)],
            catalog: catalog, snapshot: nil)
        #expect(pick1 == .init(harnessID: "claude", modelID: "claude-opus-5-5", effort: "high"))

        // 2. Antigravity wins when Claude is not installed.
        let pick2 = HomeChiefOnboardingChief.resolveAutoPick(
            rows: [readyRow("claude", .notInstalled), readyRow("antigravity", .ready), readyRow("codex", .ready)],
            catalog: catalog, snapshot: nil)
        #expect(pick2 == .init(harnessID: "antigravity", modelID: "gemini-4-neon", effort: "medium"))

        // 3. Codex wins when Claude and Antigravity are absent.
        let pick3 = HomeChiefOnboardingChief.resolveAutoPick(
            rows: [readyRow("claude", .notInstalled), readyRow("antigravity", .notSignedIn), readyRow("codex", .ready)],
            catalog: catalog, snapshot: nil)
        #expect(pick3 == .init(harnessID: "codex", modelID: "gpt-6.2-sol", effort: "medium"))

        // 4. Clean Mac returns nil (triggers Particle-1 fallback offer, never auto-picks non-ZDR).
        let pick4 = HomeChiefOnboardingChief.resolveAutoPick(
            rows: [readyRow("claude", .notInstalled), readyRow("antigravity", .notInstalled), readyRow("codex", .notInstalled)],
            catalog: catalog, snapshot: nil)
        #expect(pick4 == nil)
    }

    @Test func antigravityDefaultsToMediumEvenWithoutCatalogDefaultEffort() {
        // Matches real `agy` catalog output where efforts are ["low", "medium", "high", "xhigh"] and defaultEffort is omitted.
        let catalog: JSONValue = .object([
            "harnesses": .array([
                .object(["harness": .string("antigravity"), "models": .array([
                    .object(["id": .string("gemini-4-neon"), "name": .string("Gemini 4 Neon"),
                             "efforts": .array([.string("low"), .string("medium"), .string("high"), .string("xhigh")])]),
                ])]),
            ]),
        ])
        let health: [JSONValue] = [
            .object(["id": .string("antigravity"), "path": .string("/usr/local/bin/agy"), "auth": .string("signedIn"),
                     "authSource": .string("Google account (agy)"), "endpoint": .string("antigravity.google")]),
        ]
        let rows = HomeChiefOnboardingChief.buildHarnessRows(health: health, healthLoaded: true, catalog: catalog, snapshot: nil)
        let agyRow = rows.first { $0.id == "antigravity" }
        #expect(agyRow?.models.first?.defaultEffort == "medium")

        let pick = HomeChiefOnboardingChief.resolveAutoPick(rows: rows, catalog: catalog, snapshot: nil)
        #expect(pick == .init(harnessID: "antigravity", modelID: "gemini-4-neon", effort: "medium"))
    }

    @Test func copyHasZeroEmDashesAndTransparentReadyStatement() {
        #expect(!HomeChiefOnboardingStrings.introMessage.contains("—"))
        #expect(!HomeChiefOnboardingStrings.cleanMacStatement.contains("—"))
        #expect(!HomeChiefOnboardingStrings.cleanMacParticleSubtitle.contains("—"))
        #expect(!HomeChiefOnboardingStrings.cleanMacParticleSubtitle.localizedCaseInsensitiveContains("hosted by cmux"))
        #expect(!HomeChiefOnboardingStrings.particleOfferBody.contains("—"))

        let particle = HomeChiefOnboardingEngine.HarnessRow(
            id: "cmux", title: "Particle-1", availability: .ready,
            authSource: "cmux account (Free, Non-ZDR)", endpoint: "cmux.com/v1/inference", isFreeFallback: true)
        let engine = HomeChiefOnboardingEngine(
            phase: .ready(autoPicked: true),
            harnesses: [
                .init(id: "claude", title: "Claude", availability: .ready, authSource: "Claude subscription (keychain)", endpoint: "api.anthropic.com"),
            ],
            particleFallback: particle,
            harness: "claude",
            models: [.init(value: "claude-opus-5-5", title: "Claude Opus 5.5")],
            model: "claude-opus-5-5",
            resolvedModelTitle: "Claude Opus 5.5",
            efforts: [.init(value: "high", title: "High")],
            effort: "high",
            resolvedEffortTitle: "High",
            authSource: "Claude subscription (keychain)",
            endpoint: "api.anthropic.com"
        )
        let line = HomeChiefOnboardingStrings.readyStatement(engine: engine)
        #expect(line == "I’ll run on Claude Opus 5.5 via your Claude subscription (api.anthropic.com). Just type whenever you’re ready.")
        #expect(!line.contains("—"))
        let pill = HomeChiefOnboardingStrings.pillParts(engine: engine)
        #expect(pill.primary == "Claude Opus 5.5" && pill.detail == "High")
    }

    @Test func cardHostsSwiftUIViewAndMeasuresHeight() {
        _ = NSApplication.shared
        let card = HomeChiefOnboardingCard()
        let particle = HomeChiefOnboardingEngine.HarnessRow(
            id: "cmux", title: "Particle-1", availability: .ready,
            authSource: "cmux account (Free, Non-ZDR)", endpoint: "cmux.com/v1/inference", isFreeFallback: true)
        let engine = HomeChiefOnboardingEngine(
            phase: .ready(autoPicked: true),
            harnesses: [
                .init(id: "claude", title: "Claude", availability: .ready, authSource: "Claude subscription (keychain)", endpoint: "api.anthropic.com"),
            ],
            particleFallback: particle,
            harness: "claude",
            models: [.init(value: "claude-opus-5-5", title: "Claude Opus 5.5")],
            model: "claude-opus-5-5",
            resolvedModelTitle: "Claude Opus 5.5",
            efforts: [.init(value: "medium", title: "Medium"), .init(value: "high", title: "High")],
            effort: "high",
            resolvedEffortTitle: "High",
            authSource: "Claude subscription (keychain)",
            endpoint: "api.anthropic.com"
        )
        let state = HomeChiefOnboardingState(engine: engine, isDevBuild: true)
        card.apply(state)
        #expect(card.height(for: 440) >= 120)
    }
}
