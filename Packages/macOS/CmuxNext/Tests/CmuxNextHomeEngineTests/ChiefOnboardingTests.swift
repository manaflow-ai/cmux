import AppKit
import CmuxNextDaemon
import CmuxHomeCore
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
/// through the settings, and its view draws Chief's messages, the model pill and the prompts and reports each click.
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

    /// Meet Chief is one conversation, not a wizard: one step, nothing before it, and ending it is for good.
    @Test func meetChiefIsOneStep() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(!onboarding.startedThisLaunch)
        onboarding.begin(freshInstall: true)
        #expect(onboarding.steps == [.meet])
        #expect(onboarding.step == .meet && !onboarding.canGoBack && onboarding.isLast)
        #expect(onboarding.startedThisLaunch, "Chief's greeting stands in for the old welcome in this launch")
        onboarding.back()
        #expect(onboarding.shows && onboarding.step == .meet)
        onboarding.next()
        #expect(!onboarding.shows)
        #expect(onboarding.startedThisLaunch, "it stays true after Meet Chief ends: the old welcome must not play then")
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

    // MARK: The view

    static let engine = HomeChiefOnboardingEngine(
        harnesses: HomeChiefOnboardingEngine.offered, harness: "claude",
        models: [.init(value: nil, title: "Default"), .init(value: "claude-opus-5-5", title: "Opus 5.5")], model: "claude-opus-5-5",
        modelTitle: "Opus 5.5", efforts: [.init(value: "low", title: "Low"), .init(value: "high", title: "High")], effort: "high",
        groups: [.init(id: "claude", title: "Claude Code", models: [.init(value: nil, title: "Default"), .init(value: "claude-opus-5-5", title: "Opus 5.5")]),
                 .init(id: "codex", title: "Codex", models: [.init(value: nil, title: "Default"), .init(value: "gpt-6.2-sol", title: "GPT-6.2 Sol")])])

    static let ready = HomeChiefOnboardingSetup(
        phase: .ready,
        connections: [.init(id: "claude", status: .ready, account: "Claude subscription", endpoint: "api.anthropic.com"),
                      .init(id: "antigravity", status: .missing), .init(id: "codex", status: .signedOut),
                      .init(id: "cmux", status: .ready, account: "cmux account", endpoint: "cmux.com")],
        winner: "claude", winnerModel: "Claude Opus 5.5", winnerModelID: "claude-opus-5-5")

    static func state(setup: HomeChiefOnboardingSetup, engine: HomeChiefOnboardingEngine? = ChiefOnboardingTests.engine) -> HomeChiefOnboardingState {
        var state = HomeChiefOnboardingState(step: .meet, index: 0, count: 1, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false, engine: engine)
        state.setup = setup
        return state
    }

    /// Chief's opening line is the agreed one, word for word, and none of its lines has a dash or an emoji.
    @Test func chiefOpensWithTheAgreedLine() {
        #expect(HomeChiefOnboardingStrings.hello
            == "I\u{2019}m Chief, your ongoing chat in cmux. I remember everything across days and weeks, and you can shape how I work just by talking to me.")
        // Each sentence is its own catalog entry; the paragraph on screen is still the agreed copy.
        #expect(HomeChiefOnboardingStrings.cleanLine
            == "I didn\u{2019}t find Claude Code, Antigravity, or Codex signed in on this Mac yet. Start right away with Particle-1 (Free), or connect your own coding agent:")
        #expect(HomeChiefOnboardingStrings.paragraph("One.", "Two.") == "One. Two.")
        #expect(HomeChiefOnboardingStrings.paragraph("\u{4E00}\u{3002}", "\u{4E8C}\u{3002}") == "\u{4E00}\u{3002}\u{4E8C}\u{3002}",
                "a full-width stop takes no space after it")
        let lines = [HomeChiefOnboardingStrings.hello, HomeChiefOnboardingStrings.about, HomeChiefOnboardingStrings.cleanLine,
                     HomeChiefOnboardingStrings.startParticle, HomeChiefOnboardingStrings.particleSubtitle,
                     HomeChiefOnboardingStrings.changeHere, HomeChiefOnboardingStrings.tryAsking] + HomeChiefOnboardingStrings.starters
        for line in lines {
            #expect(!line.contains("\u{2014}") && !line.contains("\u{2013}"), "\(line)")
            #expect(line.unicodeScalars.allSatisfy { !$0.properties.isEmojiPresentation }, "\(line)")
        }
        #expect(HomeChiefOnboardingStrings.starters.count == 4)
    }

    /// The ids of the rows Meet Chief puts in the chat for `state`, top to bottom, and its cards by row id.
    static func rows(_ state: HomeChiefOnboardingState) -> (ids: [String], cards: [String: HomeIntroCard], texts: [String: String]) {
        var cards: [String: HomeIntroCard] = [:], texts: [String: String] = [:]
        let rows = HomeChiefOnboardingRows(state: state).rows(dark: true)
        for row in rows {
            switch row.content {
            case .card(let card): cards[row.id] = card
            case .text(let text), .sent(let text): texts[row.id] = text
            }
        }
        return (rows.map(\.id), cards, texts)
    }

    /// Meet Chief is rows of the chat's own list, not a view of its own. While the check runs there is a caption and
    /// no pill; its answer adds Chief's line about what it runs on, the pill and the four prompts under the two rows
    /// already there, which keep their ids (so they do not move). A prompt's click names itself.
    @Test func theRowsShowTheCheckThenTheDefaultAndThePrompts() {
        let checking = Self.rows(Self.state(setup: .checking, engine: nil))
        #expect(checking.ids == ["chief-onboarding-0", "chief-onboarding-1", "chief-intro-checking"])
        let ready = Self.rows(Self.state(setup: Self.ready))
        #expect(ready.ids == ["chief-onboarding-0", "chief-onboarding-1", "chief-onboarding-2", "chief-intro-change", "chief-intro-pill",
                              "chief-intro-starters"])
        #expect(ready.texts["chief-onboarding-2"]
            == "By default, I\u{2019}m running on Claude Opus 5.5 via Claude Code (Claude subscription \u{00B7} api.anthropic.com), since that\u{2019}s what I detected on your Mac.")
        #expect(ready.cards["chief-intro-pill"]?.elements == [.pill(id: "picker", icon: "chief.harness.claude.dark", title: "Claude Opus 5.5",
                                                                    detail: "High \u{00B7} Bypass")])
        guard case .buttons(let starters, let stacked)? = ready.cards["chief-intro-starters"]?.elements.last else {
            Issue.record("no prompts")
            return
        }
        #expect(stacked && starters.map(\.title) == HomeChiefOnboardingStrings.starters)
        let builder = HomeChiefOnboardingRows(state: Self.state(setup: Self.ready))
        #expect(builder.target(starters[0].id) == .starter(0) && builder.target("picker") == .picker)
        #expect(HomeChiefOnboardingRows.starter(0) == HomeChiefOnboardingStrings.starters[0])
    }

    /// A Mac with nothing connected gets two ways on in the pill's place: Particle-1 at once, or Claude Code,
    /// Antigravity and Codex in the check's order, each with exactly what it needs (Install for a tool not on this
    /// Mac, Sign in for one that is installed and signed out).
    @Test func aCleanMacOffersParticleAndTheSignIns() {
        let clean = HomeChiefOnboardingSetup(phase: .clean, connections: [.init(id: "claude", status: .signedOut), .init(id: "antigravity", status: .missing),
                                                                          .init(id: "codex", status: .expired), .init(id: "cmux", status: .ready)])
        var state = Self.state(setup: clean)
        #expect(state.needsConnection && state.engineLine == HomeChiefOnboardingStrings.cleanLine)
        let rows = Self.rows(state)
        #expect(rows.ids == ["chief-onboarding-0", "chief-onboarding-1", "chief-onboarding-2", "chief-intro-connect"])
        #expect(rows.texts["chief-onboarding-2"]
            == "I didn\u{2019}t find Claude Code, Antigravity, or Codex signed in on this Mac yet. Start right away with Particle-1 (Free), or connect your own coding agent:")
        let options = rows.cards["chief-intro-connect"]?.elements ?? []
        var ids: [String] = [], actions: [String?] = []
        for case .option(let id, _, _, _, let action, _) in options {
            ids.append(id)
            actions.append(action)
        }
        #expect(ids == ["particle", "connect:claude", "connect:antigravity", "connect:codex"], "the check's order")
        #expect(actions == [nil, "Sign in", "Install", "Sign in again"])
        #expect(HomeChiefOnboardingStrings.particleSubtitle == "Free \u{00B7} Non-ZDR, shared for training")
        let builder = HomeChiefOnboardingRows(state: state)
        #expect(builder.target("particle") == .particle && builder.target("connect:codex") == .connect("codex"))

        // Particle-1 picked: Chief says so, and the pill and the prompts take the offers' place.
        state.engine?.harness = "cmux"
        #expect(!state.needsConnection)
        #expect(state.engineLine == HomeChiefOnboardingStrings.particleLine(receipt: nil))
        #expect(Self.rows(state).ids.contains("chief-intro-pill"))
    }

    /// A message sent during the check is a sent row under Meet Chief's rows until it goes.
    @Test func aMessageSentDuringTheCheckShowsAsSent() {
        var state = Self.state(setup: .checking, engine: nil)
        #expect(!Self.rows(state).ids.contains("chief-intro-held"))
        state.held = "fix the build"
        let rows = HomeChiefOnboardingRows(state: state).rows(dark: true)
        #expect(rows.last == HomeIntroRow(id: "chief-intro-held", content: .sent("fix the build")))
    }

    /// A setup failure is a card row under the others: one sentence, the detected facts, "Copy Fix Prompt" and
    /// "Retry". A retry under way changes the button in place (the row keeps its id and its place). The prompt it
    /// copies is one self-contained message: the goal, the daemon's exact words, the commands to check, and how to
    /// verify; it holds no credential.
    @Test func aFailureIsACardWithAPromptThatFixesIt() {
        var setup = Self.ready
        let failure = HomeChiefSetupFailure(kind: .expired, harness: "claude", program: "claude", version: "2.1.3", path: "/opt/homebrew/bin/claude",
                                            detail: "OAuth token has expired", login: "claude auth login", others: ["Codex: not installed"],
                                            checkedAt: Date(timeIntervalSince1970: 1_796_800_000))
        setup.failures = [failure]
        var builder = HomeChiefOnboardingRows(state: Self.state(setup: setup))
        builder.system = "macOS 27.0 (arm64)"
        let row = builder.rows(dark: true).first { $0.id == "chief-intro-failure-expired.claude" }
        guard case .card(let card)? = row?.content else {
            Issue.record("no failure card")
            return
        }
        #expect(card.framed && card.elements.first == .text("The sign-in of Claude Code expired."))
        guard case .buttons(let buttons, _)? = card.elements.last else {
            Issue.record("no buttons")
            return
        }
        #expect(buttons.map(\.title) == ["Copy Fix Prompt", "Retry"] && buttons.allSatisfy(\.isEnabled))
        #expect(builder.target(buttons[0].id) == .copyPrompt("expired.claude") && builder.target(buttons[1].id) == .retry)
        builder.state.setup.rechecking = true
        builder.copied = failure.id
        guard case .card(let busy)? = builder.rows(dark: true).first(where: { $0.id == "chief-intro-failure-expired.claude" })?.content,
              case .buttons(let waiting, _)? = busy.elements.last else {
            Issue.record("no failure card while it checks again")
            return
        }
        #expect(waiting.map(\.title) == ["Copied", "Checking\u{2026}"] && waiting.map(\.isEnabled) == [true, false])

        let prompt = HomeChiefFixPrompt.prompt(for: failure, system: "macOS 27.0 (arm64)", timeZone: TimeZone(identifier: "America/Los_Angeles") ?? .current)
        #expect(prompt.hasPrefix("Make Claude Code work with cmux Chief on this Mac."))
        for part in ["\"OAuth token has expired\"", "version 2.1.3", "/opt/homebrew/bin/claude", "macOS 27.0 (arm64)", "`command -v claude`",
                     "`claude auth login`", "Success looks like:", "Run `claude --version`; expect", "Also on this Mac: Codex: not installed",
                     "Do not print, paste or log any token"] {
            #expect(prompt.contains(part), "\(part)")
        }
    }

    /// Chief says the default while it runs, and what runs now after a pick; the chat keeps those lines.
    @Test func chiefSaysWhatItRunsOn() {
        var state = Self.state(setup: Self.ready)
        #expect(state.modelName == "Claude Opus 5.5" && state.receipt == "Claude subscription \u{00B7} api.anthropic.com")
        #expect(state.greeting.count == 3 && state.greeting[0] == HomeChiefOnboardingStrings.hello)
        state.engine?.harness = "codex"
        state.engine?.modelTitle = "GPT-6.2 Sol"
        state.engine?.model = "gpt-6.2-sol"
        #expect(state.engineLine == HomeChiefOnboardingStrings.changedLine(model: "GPT-6.2 Sol", harness: "Codex", receipt: nil))
        #expect(Self.state(setup: .checking, engine: nil).greeting.count == 2, "no engine line before the check answers")
    }

    /// The model picker under the header's name pill has its values after Meet Chief ended (the state Meet Chief
    /// itself shows is nil then), so the pill opens the picker on a Chief the person already uses. A mode picked
    /// inside a DEV preview shows there and is not the saved one.
    @Test func thePickerHasItsValuesAfterMeetChiefEnded() {
        let (defaults, suite) = Self.isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let onboarding = ChiefOnboarding(defaults: defaults, settings: FakeSettings())
        #expect(onboarding.begin(freshInstall: true))
        onboarding.finish()
        #expect(!onboarding.shows && HomeChiefOnboardingState(onboarding) == nil)
        let state = onboarding.pickerState(engine: Self.engine, setup: Self.ready)
        #expect(state.setup == Self.ready && state.engine == Self.engine && state.mode == onboarding.mode)
        #expect(HomeChiefPickerContext(state).harness == "claude")
        let other = ChiefPermissionMode.allCases.first { $0 != onboarding.mode }
        #expect(onboarding.pickerState(engine: Self.engine, setup: Self.ready, previewMode: other).mode == other)
        #expect(onboarding.mode != other, "a preview's mode is not written")
    }

    /// "By default" is true only while the check's own model runs: another model of the same harness is a change.
    @Test func anotherModelOfTheDefaultHarnessIsAChange() {
        var state = Self.state(setup: Self.ready)
        state.engine?.harness = "claude"
        state.engine?.model = "claude-opus-5-5"
        #expect(state.engineLine == HomeChiefOnboardingStrings.defaultLine(model: "Claude Opus 5.5", harness: "Claude Code",
                                                                           receipt: "Claude subscription \u{00B7} api.anthropic.com"))
        state.engine?.model = "claude-sonnet-5-5"
        state.engine?.modelTitle = "Sonnet 5.5"
        #expect(state.engineLine == HomeChiefOnboardingStrings.changedLine(model: state.modelName, harness: "Claude Code",
                                                                           receipt: "Claude subscription \u{00B7} api.anthropic.com"))
    }

    /// A list that makes its rows again (a search) draws the highlight on the row that keeps it.
    @Test func theHighlightSurvivesARebuiltList() {
        _ = NSApplication.shared
        let list = HomeChiefPickerRows()
        list.setRows([HomeChiefPickerRow(id: "a", title: "A"), HomeChiefPickerRow(id: "b", title: "B")])
        list.highlight("b")
        list.setRows([HomeChiefPickerRow(id: "b", title: "B")])
        #expect(list.highlighted == "b")
        #expect(list.views.first { $0.row.id == "b" }?.isHighlighted == true)
    }

    /// The picker's rows: a model of the running harness is one write, a model of another harness changes both, a
    /// harness that is not connected offers its sign-in, a search reads every harness, and a managed mode is no choice.
    @Test func thePickerRowsFollowTheEngineAndTheCheck() {
        var state = Self.state(setup: Self.ready)
        var context = HomeChiefPickerContext(state)
        #expect(context.detailLine == "High \u{00B7} Bypass")
        #expect(context.modelRows(harness: "claude").map(\.action) == [.model(nil), .model("claude-opus-5-5")])
        #expect(context.modelRows(harness: "claude").filter(\.isOn).map(\.title) == ["Opus 5.5"])
        #expect(context.modelRows(harness: "codex").map(\.action) == [.connect("codex")], "signed out: its sign-in, not its models")
        #expect(context.receipt("claude") == "Claude subscription \u{00B7} api.anthropic.com")
        #expect(context.need("antigravity") == HomeChiefOnboardingStrings.status(.missing) && context.need("claude") == nil)
        #expect(context.effortRows.map(\.action) == [.effort("low"), .effort("high")])
        #expect(context.modeRows.map(\.action) == [.choose(.bypass), .choose(.auto), .choose(.manual)])
        let ids = context.groupedRows().map(\.id)
        #expect(Set(ids).count == ids.count, "every row has its own identity")
        #expect(context.groupedRows(query: "opus").filter { $0.kind == .item }.map(\.title) == ["Opus 5.5"])
        #expect(context.groupedRows(query: "no such model").isEmpty)

        state.setup.connections = Self.ready.connections.map { var c = $0; if c.id == "codex" { c.status = .ready }; return c }
        state.canChooseMode = false
        state.modeManaged = true
        context = HomeChiefPickerContext(state)
        #expect(context.modelRows(harness: "codex").map(\.action) == [.engine(harness: "codex", model: nil), .engine(harness: "codex", model: "gpt-6.2-sol")])
        #expect(context.modeRows.allSatisfy { !$0.isEnabled } && context.modeLine == HomeChiefOnboardingStrings.managed)
    }

    /// Each of the four picker layouts builds from the same values, has a size and a corner radius, and takes new values.
    @Test func everyPickerLayoutBuilds() {
        _ = NSApplication.shared
        let state = Self.state(setup: Self.ready)
        let layouts: [HomeChiefPickerContentView] = [
            HomeChiefPickerConcentric(context: HomeChiefPickerContext(state), ink: .dark),
            HomeChiefPickerMenu(context: HomeChiefPickerContext(state), ink: .light),
            HomeChiefPickerSplit(context: HomeChiefPickerContext(state), ink: .dark),
            HomeChiefPickerLens(context: HomeChiefPickerContext(state), ink: .light),
        ]
        #expect(layouts.count == HomeChiefPickerStyle.allCases.count)
        for layout in layouts {
            layout.refresh()
            let size = layout.preferredSize
            #expect(size.width > 200 && size.height > 100 && layout.cornerRadius > 0, "\(type(of: layout))")
            layout.frame = NSRect(origin: .zero, size: size)
            layout.layoutSubtreeIfNeeded()
            layout.apply(HomeChiefPickerContext(Self.state(setup: .checking, engine: nil)), ink: .dark)
        }
    }

    /// Every layout ends in "More Settings…" (Settings > Chief): one link, no glass of its own, and its click is
    /// the picker's `moreSettings`.
    @Test func everyPickerLayoutEndsInMoreSettings() {
        _ = NSApplication.shared
        let state = Self.state(setup: Self.ready)
        let layouts: [HomeChiefPickerContentView] = [
            HomeChiefPickerConcentric(context: HomeChiefPickerContext(state), ink: .dark),
            HomeChiefPickerMenu(context: HomeChiefPickerContext(state), ink: .dark),
            HomeChiefPickerSplit(context: HomeChiefPickerContext(state), ink: .dark),
            HomeChiefPickerLens(context: HomeChiefPickerContext(state), ink: .dark),
        ]
        for layout in layouts {
            var actions: [HomeChiefOnboardingAction] = []
            layout.onAction = { actions.append($0) }
            layout.refresh()
            layout.frame = NSRect(origin: .zero, size: layout.preferredSize)
            layout.layoutSubtreeIfNeeded()
            #expect(layout.more.title == "More Settings\u{2026}")
            #expect(layout.more.superview != nil && !layout.more.isHidden, "\(type(of: layout))")
            #expect(layout.bounds.contains(layout.more.convert(layout.more.bounds, to: layout)), "\(type(of: layout))")
            layout.more.onClick()
            #expect(actions == [.moreSettings], "\(type(of: layout))")
        }
    }

    /// The picker's keys go from group to group (the search field keeps the keyboard): Tab goes through every group
    /// and comes back to the models, where the keyboard starts; an arrow across a group goes to the one beside it.
    @Test func thePickerKeysGoThroughEveryGroup() {
        _ = NSApplication.shared
        let state = Self.state(setup: Self.ready)
        let layouts: [(HomeChiefPickerContentView, groups: Int)] = [
            (HomeChiefPickerConcentric(context: HomeChiefPickerContext(state), ink: .dark), 5),
            (HomeChiefPickerMenu(context: HomeChiefPickerContext(state), ink: .dark), 3),
            (HomeChiefPickerSplit(context: HomeChiefPickerContext(state), ink: .dark), 6),
        ]
        for (layout, groups) in layouts {
            layout.refresh()
            let start = layout.activeZone
            var seen: Set<Int> = [start]
            for _ in 0 ..< groups {
                #expect(layout.takeKey(.tab), "\(type(of: layout))")
                seen.insert(layout.activeZone)
            }
            #expect(layout.activeZone == start, "Tab comes back round: \(type(of: layout))")
            #expect(seen.count > 1, "\(type(of: layout))")
            #expect(layout.takeKey(.backtab) && layout.activeZone != start)
            layout.activatePrimaryZone()
            #expect(layout.activeZone == start)
        }
        // Layout 1: Left from the models is the harness rail, and Right comes back.
        let concentric = layouts[0].0, models = concentric.activeZone
        concentric.takeKey(.left)
        #expect(concentric.activeZone != models)
        concentric.takeKey(.right)
        #expect(concentric.activeZone == models)
    }

    /// The keyboard's place shows as a fill and never as the system's focus ring; a segment in a picker never takes
    /// the keys from the search field.
    @Test func noControlDrawsAFocusRing() {
        _ = NSApplication.shared
        #expect(HomeChiefPickerSearchField().field.focusRingType == .none)
        let segments = HomeChiefOnboardingSegments()
        segments.setItems([(value: "low", title: "Low"), (value: "high", title: "High")])
        #expect(segments.buttons.allSatisfy { !$0.acceptsFirstResponder })
        segments.cursor = "low"
        #expect(segments.buttons.map(\.showsFocus) == [true, false])
        #expect(segments.moveCursor(1) && segments.cursor == "high" && !segments.moveCursor(1))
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

    /// The harnesses in the order the startup check prefers them, then Particle-1.
    @Test func theOfferedHarnessesAreInTheChecksOrder() {
        #expect(HomeChiefOnboardingEngine.offered.map(\.id) == ["claude", "antigravity", "codex", "cmux"])
        #expect(HomeChiefOnboardingEngine.card(for: "claude-cr") == "claude")
        #expect(HomeChiefOnboardingEngine.card(for: "muse") == nil)
    }

    /// The segmented track is round from the start (the lab's 8 point radius), not only after a scale change.
    @Test func theSegmentTrackIsRoundAtDefaultScale() {
        let segments = HomeChiefOnboardingSegments()
        #expect(segments.layer?.cornerRadius == HomeChiefOnboardingSegments.radius)
    }
}
