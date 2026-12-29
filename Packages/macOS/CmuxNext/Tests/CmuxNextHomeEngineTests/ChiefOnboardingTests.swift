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

    /// Simple first: who Chief is, then what it may do, then how cmux looks; Back goes one step back, and the last
    /// step's button ends it.
    @Test func theStepsGoFromSimpleToMoreAndTheLastOneStartsTheChat() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        onboarding.begin(freshInstall: true)
        #expect(onboarding.steps == [.meet, .harness, .customize])
        #expect(!onboarding.canGoBack)
        onboarding.back()
        #expect(onboarding.step == .meet)
        onboarding.next()
        #expect(onboarding.step == .harness && onboarding.canGoBack)
        onboarding.next()
        #expect(onboarding.step == .customize && onboarding.isLast)
        onboarding.back()
        #expect(onboarding.step == .harness)
        onboarding.next()
        onboarding.next()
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

    /// The card draws each step (its rows, its controls, its button) and reports each click.
    @Test func theCardDrawsEachStepAndReportsItsClicks() throws {
        _ = NSApplication.shared
        let card = HomeChiefOnboardingCard()
        var clicks: [HomeChiefOnboardingAction] = []
        card.onAction = { clicks.append($0) }
        let engine = HomeChiefOnboardingEngine(
            harnesses: [.init(id: "claude", title: "Claude", isDefault: true), .init(id: "codex", title: "Codex", isDefault: false)],
            harness: "claude", models: [.init(value: nil, title: "Default"), .init(value: "opus", title: "Opus")], model: nil,
            modelTitle: "Default", efforts: [.init(value: "low", title: "Low"), .init(value: "high", title: "High")], effort: "low")
        var state = HomeChiefOnboardingState(step: .meet, index: 0, count: 3, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false, engine: engine)
        state.chiefName = "Chief"
        card.apply(state)
        #expect(card.features.count == 3, "agents, memory, follow-ups")
        #expect(card.back.isHidden && card.tiles.isEmpty)
        #expect(card.primary.title == HomeChiefOnboardingStrings.next)
        #expect(card.height(for: 400) > 0)

        state.step = .harness
        state.index = 1
        card.apply(state)
        #expect(card.features.isEmpty && card.tiles.map(\.id) == ["claude", "codex"])
        #expect(card.tiles.filter(\.isOn).map(\.id) == ["claude"])
        #expect(!card.modelPopup.isHidden && !card.effortSegments.isHidden && !card.back.isHidden)
        _ = card.tiles[1].accessibilityPerformPress()
        _ = card.autoRouteSwitch.accessibilityPerformPress()

        state.step = .customize
        state.index = 2
        card.apply(state)
        #expect(card.tiles.isEmpty && !card.avatar.isHidden && card.nameField.stringValue == "Chief")
        #expect(card.modeSegments.selected == ChiefPermissionMode.bypass.rawValue)
        #expect(card.modeHint.stringValue == HomeChiefOnboardingStrings.modeDetail(.bypass))
        #expect(card.primary.title == HomeChiefOnboardingStrings.start)
        card.modeSegments.onPick(ChiefPermissionMode.auto.rawValue)
        _ = card.avatar.accessibilityPerformPress()
        _ = card.primary.accessibilityPerformPress()
        _ = card.skip.accessibilityPerformPress()

        #expect(clicks == [.harness("codex"), .autoRoute(true), .choose(.auto), .editPhoto, .next, .skip])
    }

    /// A managed mode is shown but not offered, with who sets it.
    @Test func theCardShowsAManagedModeAsNotAChoice() {
        let state = HomeChiefOnboardingState(step: .customize, index: 2, count: 3, mode: .manual, canChooseMode: false, modeManaged: true,
                                             autoRoute: false, writeFailed: false)
        let card = HomeChiefOnboardingCard()
        card.apply(state)
        #expect(card.modeSegments.selected == ChiefPermissionMode.manual.rawValue)
        #expect(!card.modeSegments.isEnabled)
        #expect(card.modeHint.stringValue == HomeChiefOnboardingStrings.managed)
    }

    /// A message typed in the box answers the step (Lucas 2026-12-08): meet goes on with the typed line as the
    /// person's answer, a harness's name picks it, anything else asks again, and on customize it is Chief's name.
    @Test func typedAnswersDriveTheSteps() {
        var state = HomeChiefOnboardingState(step: .meet, index: 0, count: 3, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false)
        state.engine = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "claude", models: [],
                                                 model: nil, modelTitle: "Default (Opus 5.5)", efforts: [], effort: nil)
        state.chiefName = "Chief"
        let card = HomeChiefOnboardingCard()
        var clicks: [HomeChiefOnboardingAction] = []
        card.onAction = { clicks.append($0) }
        card.apply(state)
        #expect(card.takeAnswer("let's go"))
        #expect(clicks == [.next])

        state.step = .harness
        state.index = 1
        card.apply(state)
        #expect(card.history.map(\.answer.text) == ["let's go"])
        #expect(card.takeAnswer("what?"))
        #expect(card.takeAnswer("hello"))
        // Each message it cannot use shows as sent, and Chief answers each one under it.
        #expect(card.retries.map(\.sent.text) == ["what?", "hello"])
        #expect(card.retries.allSatisfy { $0.reply.text == HomeChiefOnboardingStrings.harnessUnknown })
        #expect(card.takeAnswer("use Codex please"))
        #expect(clicks == [.next, .harness("codex"), .next])

        state.step = .customize
        state.index = 2
        card.apply(state)
        #expect(card.history.map(\.answer.text) == ["let's go", "use Codex please"])
        #expect(card.takeAnswer("Call me Jarvis."))
        #expect(clicks.last == .rename("Jarvis") && card.nameField.stringValue == "Jarvis")

        // Back drops the answers of the steps after the one shown.
        state.step = .meet
        state.index = 0
        card.apply(state)
        #expect(card.history.isEmpty && card.replies.isEmpty)
    }

    /// Continue answers for the person in the lab's words: the meet line, then the harness and its model.
    @Test func continueAnswersInTheLabsWords() {
        var state = HomeChiefOnboardingState(step: .customize, index: 2, count: 3, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: true, writeFailed: false)
        state.engine = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "claude", models: [],
                                                 model: nil, modelTitle: "Default (Opus 5.5)", efforts: [], effort: nil)
        let card = HomeChiefOnboardingCard()
        card.apply(state)
        #expect(card.history.map(\.answer.text) == [
            HomeChiefOnboardingStrings.meetReply,
            HomeChiefOnboardingStrings.harnessReply(harness: "Claude", model: "Opus 5.5", autoRoute: true),
        ])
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
        #expect(HomeChiefOnboardingCard.shortModel(engine) == "Opus 5.5")
        snapshot.model = "claude-sonnet-5-5"
        let chosen = HomeChiefOnboardingChief.engine(snapshot)
        #expect(chosen.model == "claude-sonnet-5-5" && chosen.modelChosen && chosen.modelTitle == "Sonnet 5.5")
    }

    @Test func switchingHarnessKeepsItsResolvedModelAndAnUnlistedReleaseIsSelectable() throws {
        let catalog = try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: Data(#"""
        {"harnesses":[{"harness":"claude","models":[
          {"id":"default","name":"Default","resolvedModel":"claude-sonnet-5-5"},
          {"id":"claude-opus-5-5","name":"Opus 5.5"},
          {"id":"claude-sonnet-5-5","name":"Sonnet 5.5"}
        ]}]}
        """#.utf8))
        var snapshot = HomeChiefSnapshot(harness: "codex", model: nil, effort: nil, avatar: nil, turns: [])
        let picked = HomeChiefOnboardingChief.Picks(harness: "claude", model: .some(nil), effort: nil)
        let switched = HomeChiefOnboardingChief.engine(snapshot, picked: picked, catalog: catalog)
        #expect(switched.model == "claude-sonnet-5-5")
        #expect(!switched.modelChosen)
        snapshot.harness = "claude"
        snapshot.effective = ChiefEngineReport.Engine(harness: "claude", model: "claude-new")
        let live = HomeChiefOnboardingChief.engine(snapshot, catalog: catalog)
        #expect(live.model == "claude-new")
        #expect(live.models.contains { $0.value == "claude-new" })
        snapshot.effective = nil
        let unknown = HomeChiefOnboardingChief.engine(snapshot)
        #expect(unknown.model == nil && unknown.modelTitle == HomeEngineStrings.automaticModel)
    }

    /// A chosen model's title keeps its parentheses: only a "Default (…)" item is cut.
    @Test func aChosenModelKeepsItsNameInTheAnswer() {
        let engine = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "claude", models: [],
                                               model: "opus[1m]", modelTitle: "Opus (1M context)", efforts: [], effort: nil)
        #expect(HomeChiefOnboardingCard.shortModel(engine) == "Opus (1M context)")
    }

    /// The harness step offers the lab's four cards, OpenCode in Particle-1's old place, with no Free tag or notice.
    @Test func openCodeIsOfferedInParticlesPlace() {
        #expect(HomeChiefOnboardingEngine.offered.map(\.id) == ["claude", "codex", "antigravity", "opencode"])
        #expect(HomeChiefOnboardingEngine.card(for: "claude-cr") == "claude")
        #expect(HomeChiefOnboardingEngine.card(for: "cmux") == nil)
        #expect(HomeChiefOnboardingEngine.card(for: "muse") == nil)
        var state = HomeChiefOnboardingState(step: .harness, index: 1, count: 3, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false)
        state.engine = HomeChiefOnboardingEngine(harnesses: HomeChiefOnboardingEngine.offered, harness: "opencode", models: [],
                                                 model: "opencode/kimi-k3", modelTitle: "Kimi K3", efforts: [], effort: nil)
        let card = HomeChiefOnboardingCard()
        card.apply(state)
        #expect(card.tiles.map(\.id) == ["claude", "codex", "antigravity", "opencode"])
        #expect(card.tiles.first { $0.id == "opencode" }?.isOn == true)
        #expect(HomeChiefOnboardingCard.shortModel(state.engine) == "Kimi K3")
        #expect(HomeChiefOnboardingStrings.harnessDetail("opencode") != nil)
    }

    /// The segmented track is round from the start (the lab's 8 point radius), not only after a scale change.
    @Test func theSegmentTrackIsRoundAtDefaultScale() {
        let segments = HomeChiefOnboardingSegments()
        #expect(segments.layer?.cornerRadius == HomeChiefOnboardingSegments.radius)
    }

    /// A typed answer names a harness by whole words: "open the code" or "octopus" never picks OpenCode or Claude.
    @Test func aTypedAnswerNamesAHarnessByWholeWords() {
        #expect(HomeChiefOnboardingCard.harness(named: "use codex please") == ChiefBackend.codex.id)
        #expect(HomeChiefOnboardingCard.harness(named: "use OpenCode") == HomeChiefOnboardingEngine.opencode)
        #expect(HomeChiefOnboardingCard.harness(named: "open the code") == nil)
        #expect(HomeChiefOnboardingCard.harness(named: "particle") == nil)
        #expect(HomeChiefOnboardingCard.harness(named: "use claude, feel free to start") == ChiefBackend.claude.id)
        #expect(HomeChiefOnboardingCard.harness(named: "carefree octopus") == nil)
    }

    /// Chief onboarding bubbles reuse the transcript's iMessage bubble outline: the tail hangs below the bottom
    /// corner inside the body's horizontal span (never jutting past the left or right edge), and the card gap
    /// clears the hanging tail.
    @Test(arguments: [(true, 1.0), (false, 1.0), (true, 1.25), (false, 1.25)] as [(Bool, CGFloat)])
    func onboardingBubbleUsesTranscriptTailGeometry(outgoing: Bool, scale: CGFloat) {
        let body = CGRect(x: 0, y: 0, width: 35 * scale, height: 30 * scale)
        let plain = HomeChiefOnboardingBubble.path(body: body, outgoing: outgoing, tail: false, scale: scale).boundingBoxOfPath
        let tailed = HomeChiefOnboardingBubble.path(body: body, outgoing: outgoing, tail: true, scale: scale).boundingBoxOfPath
        #expect(abs(plain.maxY - body.maxY) < 0.05)
        #expect(abs(tailed.minX - body.minX) < 0.05 && abs(tailed.maxX - body.maxX) < 0.05)
        let drop = tailed.maxY - body.maxY
        #expect(drop > 5.0 * scale && drop < 5.5 * scale)
        #expect(HomeChiefOnboardingCard.cardGap > drop / scale)
        let path = HomeChiefOnboardingBubble.path(body: body, outgoing: outgoing, tail: true, scale: scale)
        let tailX = outgoing ? body.maxX - 7.5 * scale : body.minX + 7.5 * scale
        let otherX = outgoing ? body.minX + 7.5 * scale : body.maxX - 7.5 * scale
        #expect(path.contains(CGPoint(x: tailX, y: body.maxY + 2.5 * scale)))
        #expect(!path.contains(CGPoint(x: otherX, y: body.maxY + 2.5 * scale)))
    }

    /// Permission mode segment titles come from Settings' `chief.permissionMode` schema choices, never the long
    /// `modeDetail` descriptions.
    @Test func permissionModeTitlesComeFromSettingsSchema() {
        _ = NSApplication.shared
        let settings = HomeChiefOnboardingSettings { nil }
        let titles = settings.modeTitles
        #expect(titles[.bypass] == "Bypass")
        #expect(titles[.auto] == "Auto")
        #expect(titles[.manual] == "Manual")
        let card = HomeChiefOnboardingCard()
        let state = HomeChiefOnboardingState(step: .customize, index: 2, count: 3, mode: .bypass, canChooseMode: true,
                                             modeManaged: false, autoRoute: false, writeFailed: false, modeTitles: titles)
        card.apply(state)
        #expect(card.modeSegments.buttons.map(\.title) == ["Bypass", "Auto", "Manual"])
    }
}
