@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
@testable import CmuxNextOnboarding
import CmuxNextTestSupport
import Foundation
import os
import Testing

/// The first-run Agents step: it comes before import and computer use, lists the installed
/// agent CLIs with acpmux's sign-in state and offers Install for a missing Claude Code or Codex, and its Sign In is Settings' own gesture (the
/// agent's `acpmux harness login` typed into a terminal tab). Continue and Skip both leave.
@MainActor @Suite(.serialized) struct OnboardingAgentsStepTests {
    @MainActor final class Terminal {
        var lines: [String] = []
        /// False: no terminal tab opens (only remote panes, a disconnected daemon).
        var opens = true
    }

    /// The daemon's `_acpmux/harness/health` answer; nil fails the call.
    @MainActor final class Health {
        var answer: String?
        /// False fails `_acpmux/harnesses` itself.
        var listed = true
        init(_ answer: String?) { self.answer = answer }
    }

    private static func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func agentsComesAheadOfImportAndComputerUse() {
        #expect(OnboardingModel.Step.allCases == [.agents, .importData, .computerUse, .makeItYours])
    }

    private func model(_ agents: [OnboardingAgent]) -> (OnboardingModel, MockAgentSignInSource) {
        let services = MockOnboardingServices()
        let source = MockAgentSignInSource(agents: agents)
        services.agentSource = source
        return (OnboardingModel(services: services, step: .agents), source)
    }

    private static let listed = [
        OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .unknown),
        OnboardingAgent(id: "codex", name: "Codex", brand: "openai", auth: .signedIn),
    ]

    @Test func theStepListsTheAgentsAndContinueEndsIt() async {
        let (model, services) = model(Self.listed)
        var completed: Bool?
        model.onEnd = { completed = $0 }
        #expect(model.steps == [.agents])
        #expect(model.primaryTitle == OnboardingStrings.continueTitle)
        #expect(model.canAdvance)
        model.stepDidAppear()
        await Self.until { model.agents.loaded }
        #expect(model.agents.agents == Self.listed)
        #expect(services.reads == [false])
        model.next()
        #expect(completed == true)
    }

    private static let missingClaude = [
        OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .unknown, installed: false),
        OnboardingAgent(id: "codex", name: "Codex", brand: "openai", auth: .signedIn),
    ]

    /// Leo (2026-11-06): offer, never auto-install. A missing agent is offered, not installed; its
    /// Install runs the installer and then goes straight to its Sign In.
    @Test func aMissingAgentIsOfferedAndItsInstallGoesStraightToSignIn() async {
        let (model, services) = model(Self.missingClaude)
        model.stepDidAppear()
        await Self.until { model.agents.loaded }
        #expect(model.agents.agents.map(\.id) == ["codex"])
        #expect(model.agents.installable.map(\.id) == ["claude"])
        #expect(services.installsRun.isEmpty, "nothing installs until Install is pressed")
        model.agents.install("codex")
        #expect(services.installsRun.isEmpty, "an installed agent has no Install")
        model.agents.install("claude")
        #expect(model.agents.installs["claude"] == .installing)
        model.agents.install("claude")
        #expect(services.installsRun.count <= 1, "a second press while one runs starts nothing")
        await Self.until { services.signIns == ["claude"] }
        #expect(services.installsRun == ["claude"])
        #expect(model.agents.installs["claude"] == nil)
        #expect(model.agents.installable.isEmpty)
        #expect(model.agents.agents.map(\.id) == ["claude", "codex"])
        #expect(model.agents.signingIn == "claude")
    }

    /// The cards share one agents model: a focus refresh from another card that supersedes the read after an
    /// install still ends that install with its Sign In (manaflow-ai/cmux#39388 review F1).
    @Test func anInstallsSignInSurvivesARefreshThatSupersedesItsRead() async {
        let (model, services) = model([OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .unknown, installed: false)])
        model.stepDidAppear()
        await Self.until { model.agents.loaded }
        #expect(model.agents.installable.map(\.id) == ["claude"])
        services.holdNextRead = true
        model.agents.install("claude")
        await Self.until { services.heldRead != nil }
        model.agents.refresh(recheck: true)
        await Self.until { services.signIns == ["claude"] }
        #expect(services.signIns == ["claude"], "the refresh's read ends the install with its Sign In")
        #expect(model.agents.installs["claude"] == nil)
        services.heldRead?.resume()
        await Self.until { services.reads.count == 3 && !model.agents.loading }
        #expect(services.signIns == ["claude"], "the superseded read starts no second Sign In")
    }

    @Test func aFailedInstallStaysBesideItsButton() async {
        let (model, services) = model(Self.missingClaude)
        services.installFails = "Claude Code did not install: offline. Install it from https://docs.anthropic.com/en/docs/claude-code/setup"
        model.stepDidAppear()
        await Self.until { model.agents.loaded }
        model.agents.install("claude")
        await Self.until { model.agents.installs["claude"] != .installing }
        #expect(model.agents.installs["claude"] == .failed(services.installFails!))
        #expect(model.agents.installable.map(\.id) == ["claude"])
        #expect(services.signIns.isEmpty)
    }

    @Test func skipEndsTheStepWithoutSigningIn() {
        let (model, services) = model(Self.listed)
        var completed: Bool?
        model.onEnd = { completed = $0 }
        model.stepDidAppear()
        model.skipStep()
        #expect(completed == false)
        #expect(services.signIns.isEmpty)
    }

    @Test func signInRunsOnlyForAnAgentNotSignedInAndTheWindowBecomingKeyRechecks() async {
        let (model, services) = model(Self.listed)
        model.stepDidAppear()
        await Self.until { model.agents.loaded }
        model.windowBecameKey()
        #expect(services.reads == [false], "no Sign In yet: coming back reads nothing")
        model.agents.signIn("codex")
        model.agents.signIn("claude")
        await Self.until { services.signIns.count == 1 }
        #expect(services.signIns == ["claude"])
        #expect(model.agents.signingIn == "claude")
        #expect(!model.agents.signInFailed)
        services.agents = [OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .signedIn), Self.listed[1]]
        model.windowBecameKey()
        await Self.until { services.reads.count == 2 && model.agents.signingIn == nil }
        #expect(services.reads == [false, true])
        #expect(model.agents.signingIn == nil, "signed in now: the step stops asking")
        model.windowBecameKey()
        #expect(services.reads == [false, true])
    }

    @Test func aSignInWithNoTerminalSaysSo() async {
        let (model, services) = model(Self.listed)
        services.signInOpens = false
        model.stepDidAppear()
        await Self.until { model.agents.loaded }
        model.agents.signIn("claude")
        await Self.until { model.agents.signInFailed }
        #expect(model.agents.signInFailed)
    }

    /// First run opens the step once, only with an installed agent CLI; an upgrade never does.
    @Test func firstRunOpensTheStepOnceAndOnlyWithAnAgent() async throws {
        func presenter() -> (OnboardingWindowPresenter, () -> [OnboardingModel.Step]) {
            var shown: [OnboardingModel.Step] = []
            let presenter = OnboardingWindowPresenter(makeModel: { step in OnboardingModel(services: MockOnboardingServices(), step: step) },
                                                      activeLook: nil, present: { shown.append($0.model.step) })
            return (presenter, { shown })
        }
        func defaults() throws -> UserDefaults {
            let suite = "cmux-agents-first-run-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(testSuiteName: suite))
            defaults.removePersistentDomain(forName: suite)
            return defaults
        }
        let source = MockAgentSignInSource(agents: Self.listed)

        let first = try defaults()
        let (opens, openShown) = presenter()
        await opens.showAgentsAtFirstRun(isFirstRun: true, source: source, defaults: first)
        await opens.showAgentsAtFirstRun(isFirstRun: true, source: source, defaults: first)
        #expect(openShown() == [.agents], "the step opens once")
        opens.controller?.close()

        let (upgrade, upgradeShown) = presenter()
        let upgraded = try defaults()
        await upgrade.showAgentsAtFirstRun(isFirstRun: false, source: source, defaults: upgraded)
        await upgrade.showAgentsAtFirstRun(isFirstRun: true, source: source, defaults: upgraded)
        #expect(upgradeShown().isEmpty, "an existing installation never gets it")

        let (none, noneShown) = presenter()
        await none.showAgentsAtFirstRun(isFirstRun: true, source: MockAgentSignInSource(), defaults: try defaults())
        await none.showAgentsAtFirstRun(isFirstRun: true, source: nil, defaults: try defaults())
        let missing = MockAgentSignInSource(agents: [OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude",
                                                                     auth: .unknown, installed: false)])
        await none.showAgentsAtFirstRun(isFirstRun: true, source: missing, defaults: try defaults())
        #expect(noneShown().isEmpty, "no agent CLI found (only ones to install): nothing opens")
    }

    /// One step at a time: the first-run step after Agents (finishing the first launch) waits until the
    /// Agents window closed; with no tool window open it goes at once.
    @Test func theNextFirstRunStepWaitsForTheAgentsWindowToClose() async throws {
        @MainActor final class Order { var steps: [String] = [] }
        // No agent CLI: nothing opens, history follows at once.
        let none = Order()
        let empty = OnboardingWindowPresenter(makeModel: { step in OnboardingModel(services: MockOnboardingServices(), step: step) },
                                              activeLook: nil, present: { _ in })
        await empty.showFirstRunSteps(isFirstRun: true, source: MockAgentSignInSource(), defaults: try #require(UserDefaults(testSuiteName: "cmux-no-agents-\(UUID().uuidString)"))) {
            none.steps.append("history")
        }
        #expect(none.steps == ["history"])

        let suite = "cmux-agents-then-history-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let presenter = OnboardingWindowPresenter(makeModel: { step in OnboardingModel(services: MockOnboardingServices(), step: step) },
                                                  activeLook: nil, present: { _ in })

        let order = Order()
        let steps = Task { @MainActor in
            await presenter.showFirstRunSteps(isFirstRun: true, source: MockAgentSignInSource(agents: Self.listed), defaults: defaults) {
                order.steps.append("history")
            }
        }
        await Self.until { presenter.controller != nil }
        order.steps.append("agents")
        for _ in 0..<20 { await Task.yield() }
        #expect(presenter.controller?.model.step == .agents)
        #expect(order.steps == ["agents"], "history waits while the Agents window shows")

        presenter.controller?.close()
        await steps.value
        #expect(order.steps == ["agents", "history"])
        #expect(presenter.controller == nil)
    }
}
