import AppKit
import CmuxNextDaemon
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import CmuxNextHomeModel
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Meet Chief: a fresh install's first-run introduction on the empty Chief chat (David Beyer's first run,
/// 2026-11-20: who Chief is, what it may do and what it does for him were unclear). It starts once, on a fresh
/// install only, holds Chief's welcome until it ends, writes the person's permission and routing picks
/// through the settings, and its card draws each step and reports each click.
@MainActor
@Suite(.serialized) struct ChiefOnboardingTests {
    /// The settings Meet Chief changes, in memory; `failing` refuses the next write.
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

    /// A defaults suite of its own, so the test never reads or writes the person's settings.
    static func isolatedDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "cmux-chief-onboarding-\(UUID().uuidString)"
        return (UserDefaults(testSuiteName: suite) ?? .standard, suite)
    }

    /// A fresh install starts it at the first step; finishing ends it for good, also on the next launch.
    @Test func aFreshInstallMeetsChiefOnceAndItEndsForGood() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!onboarding.shows)
        #expect(onboarding.begin(freshInstall: true))
        #expect(onboarding.shows && onboarding.step == .meet)
        onboarding.finish()
        #expect(!onboarding.shows)
        // The next launch: a new model over the same defaults, even one that calls itself a first run.
        let next = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!next.begin(freshInstall: true))
        #expect(!next.shows)
    }

    /// The first run shows on the only, empty Chief chat and its first message ends it. Meet Chief from the palette
    /// (``ChiefOnboarding/reopen()``) shows on any Chief chat, also one with messages and beside other Chiefs, and
    /// ends at the next message sent there.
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

    /// A relaunch before it was finished shows it again from the first step.
    @Test func aPendingOnboardingReturnsOnTheNextLaunch() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        first.begin(freshInstall: true)
        first.next()
        let relaunch = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(relaunch.shows && relaunch.step == .meet && relaunch.decided)
    }

    /// An upgrade never starts it; a launch that skips onboarding (showcase, captures) neither, and a pending
    /// one waits for the next launch that does not skip.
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

    /// Chief's welcome (and the Set Up cmux card) wait until the launch decided, and while it shows.
    @Test func theWelcomeWaitsUntilTheLaunchDecidedAndWhileItShows() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(onboarding.holdsWelcome, "a fresh launch has not decided yet: the welcome must not play first")
        onboarding.begin(freshInstall: true)
        #expect(onboarding.holdsWelcome)
        onboarding.finish()
        #expect(!onboarding.holdsWelcome)
        let (other, otherSuite) = Self.isolatedDefaults()
        defer { other.removePersistentDomain(forName: otherSuite) }
        let upgrade = ChiefOnboarding(defaults: other, settings: FakeSettings())
        upgrade.begin(freshInstall: false)
        #expect(!upgrade.holdsWelcome, "an upgrade's welcome is never held")
    }

    /// One conversation, no wizard: a single step, and finishing it ends Meet Chief for good.
    @Test func itIsOneStepAndFinishingEndsIt() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        onboarding.begin(freshInstall: true)
        #expect(onboarding.steps == [.meet])
        #expect(onboarding.startedThisLaunch)
        onboarding.finish()
        #expect(!onboarding.shows)
        #expect(defaults.string(forKey: ChiefOnboarding.stateKey) == "done")
    }

    /// A permission pick shows at once and is written as the person's setting.
    @Test func aPermissionPickShowsAtOnceAndIsWritten() async {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FakeSettings()
        let onboarding = ChiefOnboarding(defaults: defaults, settings: settings)
        onboarding.begin(freshInstall: true)
        #expect(onboarding.mode == .bypass, "the card shows the mode in effect, Bypass by default")
        let write = onboarding.choose(.auto)
        #expect(onboarding.mode == .auto, "the pick shows before its write ends")
        await write?.value
        #expect(settings.writes == ["mode=auto"])
        #expect(onboarding.mode == .auto && settings.mode == .auto && !onboarding.writeFailed)
        #expect(onboarding.choose(.auto) == nil, "the mode in effect is not written again")
    }

    /// A pick that does not save puts the setting's mode back and says so.
    @Test func aPickThatDoesNotSaveShowsTheSettingAgain() async {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FakeSettings()
        settings.failing = true
        let onboarding = ChiefOnboarding(defaults: defaults, settings: settings)
        onboarding.begin(freshInstall: true)
        await onboarding.choose(.manual)?.value
        #expect(onboarding.mode == .bypass)
        #expect(onboarding.writeFailed)
        settings.failing = false
        await onboarding.choose(.manual)?.value
        #expect(onboarding.mode == .manual && !onboarding.writeFailed)
    }

    /// An administrator's mode is shown, never offered.
    @Test func aManagedModeIsNotOffered() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FakeSettings()
        settings.mode = .manual
        settings.modeManaged = true
        let onboarding = ChiefOnboarding(defaults: defaults, settings: settings)
        #expect(!onboarding.canChooseMode)
        #expect(onboarding.choose(.bypass) == nil)
        #expect(settings.writes.isEmpty && onboarding.mode == .manual)
    }

    /// Subagent routing is written as picked and shows at once.
    @Test func autoRouteIsWrittenAsPicked() async {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FakeSettings()
        let onboarding = ChiefOnboarding(defaults: defaults, settings: settings)
        let write = onboarding.chooseAutoRoute(true)
        #expect(onboarding.autoRoute, "the pick shows before its write ends")
        await write?.value
        #expect(settings.writes == ["autoRoute=true"] && settings.autoRouteSubagents)
    }

    /// Its modes are the values the setting takes, so every pick is a write Settings accepts.
    @Test func itsValuesAreTheSettingsOwn() throws {
        let mode = try #require(SettingsSchema.descriptor(for: ["chief", "permissionMode"]))
        for value in ChiefPermissionMode.allCases { #expect(mode.accepts(.string(value.rawValue)), "\(value)") }
        #expect(mode.defaultValue == .string(ChiefPermissionMode.default.rawValue))
    }

    /// The card is Chief's conversation: the greeting and what it does; while the check runs, a spinner and no
    /// pill; once it ends, "By default, I’m running on …", the model pill and the four prompts, each sent as a message.
    @Test func theCardChecksThenSaysWhatItRunsOnAndSendsPrompts() throws {
        _ = NSApplication.shared
        let card = HomeChiefOnboardingCard()
        var clicks: [HomeChiefOnboardingAction] = []
        card.onAction = { clicks.append($0) }
        var engine = HomeChiefOnboardingEngine(
            harnesses: HomeChiefOnboardingEngine.offered, harness: "claude",
            models: [.init(value: nil, title: "Default (Opus 5.5)"), .init(value: "claude-opus-5-5", title: "Opus 5.5")],
            model: "claude-opus-5-5", modelTitle: "Opus 5.5", efforts: [.init(value: "high", title: "High")], effort: "high")
        engine.detection = .checking
        var state = HomeChiefOnboardingState(step: .meet, index: 0, count: 1, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false, engine: engine)
        card.apply(state)
        #expect(card.greeting.text == HomeChiefOnboardingStrings.greeting)
        #expect(!card.checking.isHidden && card.pill.isHidden && card.detected.isHidden)
        #expect(card.height(for: 400) > 0)

        engine.detection = .resolved
        engine.detected = .init(harness: "claude", modelTitle: "Opus 5.5", authSource: "Claude subscription",
                                endpoint: "api.anthropic.com", noneSignedIn: false)
        state.engine = engine
        card.apply(state)
        #expect(card.checking.isHidden && !card.pill.isHidden)
        #expect(card.detected.text == HomeChiefOnboardingStrings.detected(model: "Opus 5.5", harness: "Claude Code",
                                                                          account: "Claude subscription · api.anthropic.com"))
        #expect(card.particle.isHidden && card.offers.isHidden)
        #expect(card.starters.count == 4)
        _ = card.starters[1].accessibilityPerformPress()
        #expect(clicks == [.starter(HomeChiefOnboardingStrings.starters[1])])
    }

    /// No Claude, Antigravity or Codex signed in: Chief says so and offers a sign-in or install for each.
    @Test func aCleanMacOffersSignIns() {
        _ = NSApplication.shared
        var engine = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "cmux", models: [],
                                               model: nil, modelTitle: "Particle-1", efforts: [], effort: nil)
        engine.accounts = [.init(id: "claude", installed: true, ready: false, authSource: "Not signed in", endpoint: nil)]
        engine.detected = .init(harness: "cmux", modelTitle: "Particle-1", authSource: nil, endpoint: nil, noneSignedIn: true)
        let state = HomeChiefOnboardingState(step: .meet, index: 0, count: 1, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false, engine: engine)
        let card = HomeChiefOnboardingCard()
        card.apply(state)
        #expect(card.detected.text == HomeChiefOnboardingStrings.noneSignedIn)
        #expect(!card.particle.isHidden && !card.offers.isHidden)
        // Exactly what each needs: Claude Code is installed (Sign in), the others are not (Install).
        #expect(card.offers.rows.map(\.button.title) == [HomeChiefOnboardingStrings.signInShort, HomeChiefOnboardingStrings.install,
                                                          HomeChiefOnboardingStrings.install])
        // Never "hosted": Particle-1 is free, non-ZDR and shared for training.
        #expect(!HomeChiefOnboardingStrings.particleSubtitle.localizedCaseInsensitiveContains("hosted"))
        #expect(!HomeChiefOnboardingStrings.noneSignedIn.localizedCaseInsensitiveContains("hosted"))
        var clicks: [HomeChiefOnboardingAction] = []
        card.onAction = { clicks.append($0) }
        card.offers.rows[0].button.onClick()
        card.offers.rows[2].button.onClick()
        #expect(clicks == [.signIn("claude"), .install("codex")])
    }

    /// The model popup has no Default item (Lucas 2026-12-08): while no model is chosen it checks the model
    /// the harness's default runs and names it, and the answer names it as it is ("Opus (1M context)" too).
    @Test func theModelPopupShowsTheModelTheDefaultRuns() {
        var snapshot = HomeChiefSnapshot(harness: "claude", model: nil, effort: nil, avatar: nil, turns: [])
        snapshot.models = [
            ChiefEngineReport.Model(id: "default", name: "Default (recommended)", resolvedModel: "claude-opus-5-5"),
            ChiefEngineReport.Model(id: "claude-opus-5-5", name: "Claude Opus 5.5", family: "Opus", provider: "anthropic",
                                    shortName: "Opus 5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
            ChiefEngineReport.Model(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", family: "Sonnet", provider: "anthropic",
                                    shortName: "Sonnet 5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
        ]
        snapshot.efforts = ["low", "medium", "high"]
        snapshot.effective = ChiefEngineReport.Engine(harness: "claude", model: nil, effort: "medium")
        let engine = HomeChiefOnboardingChief.engine(snapshot)
        guard HomeChiefEngineTitles(snapshot).standingModel != nil else {
            // A pinned FFI from before the standing rows: Default heads the list, as before.
            #expect(engine.models.first?.value == nil && engine.model == nil)
            return
        }
        #expect(!engine.models.contains { $0.value == nil }, "no Default item")
        #expect(engine.model == "claude-opus-5-5" && !engine.modelChosen)
        #expect(engine.modelTitle == "Opus 5.5")
        #expect(engine.effort == "medium")
        #expect(engine.shortModelTitle == "Opus 5.5")
        snapshot.model = "claude-sonnet-5-5"
        let chosen = HomeChiefOnboardingChief.engine(snapshot)
        #expect(chosen.model == "claude-sonnet-5-5" && chosen.modelChosen && chosen.modelTitle == "Sonnet 5.5")
    }

    /// A chosen model's title keeps its parentheses: only a "Default (…)" item is cut.
    @Test func aChosenModelKeepsItsNameInTheAnswer() {
        let engine = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "claude", models: [],
                                               model: "opus[1m]", modelTitle: "Opus (1M context)", efforts: [], effort: nil)
        #expect(engine.shortModelTitle == "Opus (1M context)")
    }

    /// The picker offers the lab's four harnesses; a Claude route shows as Claude.
    @Test func theOfferedHarnesses() {
        #expect(HomeChiefOnboardingEngine.offered.map(\.id) == ["claude", "codex", "antigravity", "cmux"])
        #expect(HomeChiefOnboardingEngine.card(for: "claude-cr") == "claude")
        #expect(HomeChiefOnboardingEngine.card(for: "muse") == nil)
        let particle = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "cmux", models: [],
                                                 model: nil, modelTitle: "Default (cmux)", efforts: [], effort: nil)
        #expect(particle.shortModelTitle == HomeChiefOnboardingStrings.particle)
        let claude = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "claude", models: [],
                                               model: nil, modelTitle: "Default (Opus 5.5)", efforts: [], effort: nil)
        #expect(claude.shortModelTitle == "Opus 5.5")
    }

    /// The segmented track is round from the start (the lab's 8 point radius), not only after a scale change.
    @Test func theSegmentTrackIsRoundAtDefaultScale() {
        let segments = HomeChiefOnboardingSegments()
        #expect(segments.layer?.cornerRadius == HomeChiefOnboardingSegments.radius)
    }
}
