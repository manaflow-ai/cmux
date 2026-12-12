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

    /// `_acpmux/harnesses` rows joined with `_acpmux/harness/health`: a terminal profile, a
    /// harness that cannot start and one the check did not find on this Mac stay out.
    private func make(health: String?, extra: [AcpmuxHarnessRow] = []) async -> (SettingsHarnesses, Terminal) {
        await make(health: Health(health), extra: extra)
    }

    private func make(health: Health, extra: [AcpmuxHarnessRow] = []) async -> (SettingsHarnesses, Terminal) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-onboarding-agents-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
                                            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let terminal = Terminal()
        let rows: [AcpmuxHarnessRow] = [
            .init(id: "claude", kind: "claude-stdio", source: "path"),
            .init(id: "codex", kind: "acp", source: "path"),
            .init(id: "gemini", kind: "acp", source: "path"),
            .init(id: "broken", kind: "acp", source: "config", problem: "launcher failed"),
            .init(id: "shell", kind: "terminal", source: "user-file"),
            .init(id: "mine", name: "My Agent", kind: "acp", source: "user-file"),
        ] + extra
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in
                guard await health.listed else { throw AcpmuxRPCError(code: -32000, message: "daemon gone") }
                return rows
            },
            fetchHealth: { _, _ in
                guard let answer = await health.answer else { throw AcpmuxRPCError(code: -32601, message: "method not found") }
                return Data(answer.utf8)
            },
            openTerminal: { line in
                guard terminal.opens else { return false }
                terminal.lines.append(line)
                return true
            },
            accountsCall: { _, _, _ in throw AcpmuxRPCError(code: -32601, message: "method not found") })
        return (harnesses, terminal)
    }

    @Test func signInRowsAreTheInstalledHarnessesWithTheirAuth() async {
        let (harnesses, _) = await make(health: """
        {"harnesses":[
          {"id":"claude","path":"/opt/homebrew/bin/claude","version":"2.1.0","auth":"unknown"},
          {"id":"codex","path":"/opt/homebrew/bin/codex","version":"0.50.0","auth":"signedIn"},
          {"id":"gemini","path":null,"version":null,"auth":"unknown","problem":"not installed"},
          {"id":"mine","path":"/usr/local/bin/mine","auth":"expired"}
        ]}
        """)
        let rows = await harnesses.agentSignIns(recheck: false)
        #expect(rows.filter { $0.installed }.map(\.id) == ["claude", "codex", "gemini", "broken", "mine"])
        #expect(rows.prefix(2).map(\.name) == ["Claude Code", "Codex"])
        #expect(rows.filter { $0.installed }.last?.name == "My Agent")
        #expect(rows.map(\.auth) == [.unknown, .signedIn, .unknown, .unknown, .expired])
        #expect(rows.filter { $0.installed }.count == 5, "listed is installed: the model picker's list")
        #expect(rows[0].brand != nil)
    }

    /// One row per agent: Chief and a second profile of a listed agent (a `claude-blank.toml` named
    /// "Claude (blank)", Codex's app-server, OpenCode's v2) are not agents of their own; a harness whose
    /// first word no other row has (GitHub Copilot, Muse Code beside its terminal profile) is.
    @Test func secondProfilesOfAListedAgentAndChiefAreNotAgents() {
        let ids: Set<String> = ["claude", "claude-blank", "claude-custom", "codex", "codex-acp", "codex-app-server",
                                "opencode", "opencode-v2", "chief", "github-copilot", "muse-code", "hermes-agent"]
        let listed = ids.sorted().filter { OnboardingAgent.listsAsAgent($0, among: ids) }
        #expect(listed == ["claude", "codex", "github-copilot", "hermes-agent", "muse-code", "opencode"])
        #expect(OnboardingAgent.listsAsAgent("Claude-Blank", among: ["claude"]) == false)
        #expect(OnboardingAgent.listsAsAgent("claude-blank", among: ["claude-blank"]), "no Claude Code row: the profile is the agent")
    }

    /// acpmux's adapters are never agents, even with no row of the agent they run: Codex then shows under More
    /// agents, not a "codex-acp" row beside it (review of manaflow-ai/cmux#77041).
    @Test func anAdapterIsNeverAnAgentEvenAlone() {
        for id in ["codex-acp", "codex-app-server", "opencode-v2"] {
            #expect(OnboardingAgent.listsAsAgent(id, among: [id]) == false)
        }
    }

    /// Late discovery reads again only while Claude Code or Codex is missing: Antigravity, OpenCode and Pi missing
    /// (most Macs) costs no extra reads.
    @Test func lateDiscoveryStopsOnceClaudeCodeAndCodexAreFound() async {
        let found = ["claude", "codex"].map { OnboardingAgent(id: $0, name: $0, brand: $0, auth: .signedIn) }
        let missing = ["antigravity", "opencode", "pi"].map { OnboardingAgent(id: $0, name: $0, brand: $0, auth: .unknown, installed: false) }
        let source = MockAgentSignInSource(agents: found + missing)
        let model = AgentsStepModel(source: source)
        model.lateDiscovery = (first: .milliseconds(10), reads: 3)
        defer { model.stop() }
        model.start()
        await Self.until { model.loaded }
        #expect(model.installable.map { $0.id } == ["antigravity", "opencode", "pi"])
        try? await Task.sleep(for: .milliseconds(150))
        #expect(source.reloads == 0, "no reload while only agents most Macs lack are missing")
        #expect(source.reads.count == 1)
    }

    /// Discovery that lands after the step's first read (acpmux still reading the login shell's PATH): Claude Code
    /// and Codex first read as missing turn into their installed rows by themselves, no click and no focus (Leo:
    /// "did we still expect to see the "Install" on claude/codex? ... do we properly detect them later?").
    @Test func lateDiscoveryTurnsInstallIntoTheInstalledRowLive() async {
        let missing = ["claude", "codex"].map { OnboardingAgent(id: $0, name: $0, brand: $0, auth: .unknown, installed: false) }
        let source = MockAgentSignInSource(agents: missing)
        source.listedAfterReload = ["claude", "codex"].map { OnboardingAgent(id: $0, name: $0, brand: $0, auth: .signedOut) }
        let model = AgentsStepModel(source: source)
        model.lateDiscovery = (first: .milliseconds(20), reads: 3)
        defer { model.stop() }
        model.start()
        await Self.until { model.loaded && model.installable.isEmpty }
        #expect(model.installable.isEmpty, "no Install left for a CLI acpmux found late")
        #expect(model.agents.map(\.id) == ["claude", "codex"])
        #expect(source.reloads >= 1, "acpmux looked for the CLIs again")
        let reads = source.reads.count
        try? await Task.sleep(for: .milliseconds(100))
        #expect(source.reads.count == reads, "nothing missing: no more reads")
    }

    /// cmux's own harnesses (Chief, UniiChat, the Cloud bridge) are never onboarding agents (Leo, of a "unii" row
    /// with UniiChat's sign-in error: "this is weird"); Claude Code and Codex lead every list.
    @Test func cmuxsOwnHarnessesAreNotAgentsAndClaudeAndCodexLead() async {
        let ids: Set<String> = ["unii", "chief", "cloud-v2", "claude", "codex", "gemini"]
        #expect(ids.sorted().filter { OnboardingAgent.listsAsAgent($0, among: ids) } == ["claude", "codex", "gemini"])
        #expect(OnboardingAgent.claudeAndCodexFirst(["unii", "gemini", "codex", "claude"]) { $0 } == ["claude", "codex", "unii", "gemini"])
        let (harnesses, _) = await make(health: nil, extra: [.init(id: "unii", kind: "acp", source: "discovered"),
                                                             .init(id: "chief", kind: "acp", source: "discovered")])
        let rows = await harnesses.agentSignIns(recheck: false)
        #expect(!rows.contains { OnboardingAgent.cmuxHarnessIDs.contains($0.id) })
        #expect(rows.prefix(2).map(\.id) == ["claude", "codex"])
    }

    @Test func aDaemonWithoutHealthListsEveryHarnessAsUnknown() async {
        let (harnesses, _) = await make(health: nil)
        let rows = await harnesses.agentSignIns(recheck: false)
        #expect(rows.filter { $0.installed }.map(\.id) == ["claude", "codex", "gemini", "broken", "mine"])
        #expect(rows.allSatisfy { $0.auth == .unknown })
        #expect(rows.first { $0.id == "broken" }?.problem == "launcher failed", "a harness that cannot start is listed with why")
    }

    /// cmux's Cloud bridge (`cloud-v2`) is no agent: neither onboarding's Agents list nor Settings > Harnesses shows
    /// a row for it, found and signed in or not (a from-zero Mac listed "Cloud v2" as an agent).
    @Test func theCloudBridgeIsNeverListedAsAnAgent() async {
        let bridge = AcpmuxHarnessRow(id: "cloud-v2", name: "Cloud v2", kind: "acp", source: "config")
        let (harnesses, _) = await make(health: """
        {"harnesses":[
          {"id":"claude","path":"/opt/homebrew/bin/claude","version":"2.1.0","auth":"signedIn"},
          {"id":"cloud-v2","path":"/usr/local/bin/cmux-bridge","version":"1.0.0","auth":"signedIn"}
        ]}
        """, extra: [bridge])
        #expect(bridge.isCloudBridge)
        let rows = await harnesses.agentSignIns(recheck: false)
        #expect(!rows.contains { $0.id == "cloud-v2" || $0.name == "Cloud v2" })
        let settings = harnesses.state["harnesses"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
        #expect(settings.contains("claude"))
        #expect(!settings.contains("cloud-v2"))

        let (none, _) = await make(health: nil, extra: [bridge])
        #expect(!(await none.agentSignIns(recheck: false)).contains { $0.id == "cloud-v2" }, "nor with no health answer")
    }

    /// An installed agent whose `--version` probe fails (a wrapper script that does not take the flag) is not
    /// hidden: it is listed as installed, its status is the probe's error, and its Sign In stays. Settings shows
    /// the same text on its row.
    @Test func anInstalledAgentWhoseProbeFailsStaysListedWithItsProblemAndSignIn() async {
        let (harnesses, _) = await make(health: """
        {"harnesses":[
          {"id":"claude","path":"/Users/me/.local/bin/claude-wrapper","version":null,"auth":"signedIn",
           "problem":"`claude-wrapper --version` failed: exec: --: invalid option"},
          {"id":"codex","path":"/opt/homebrew/bin/codex","version":"0.50.0","auth":"signedIn"},
          {"id":"broken","path":"/usr/local/bin/broken","auth":"unknown"}
        ]}
        """)
        let rows = await harnesses.agentSignIns(recheck: false)
        let claude = rows.first { $0.id == "claude" }
        #expect(claude?.installed == true)
        #expect(claude?.problem == "`claude-wrapper --version` failed: exec: --: invalid option")
        #expect(claude?.offersSignIn == true, "the failed probe cannot vouch for its sign-in")
        #expect(rows.first { $0.id == "codex" }?.problem == nil)
        #expect(rows.first { $0.id == "codex" }?.offersSignIn == false)
        #expect(rows.first { $0.id == "broken" }?.problem == "launcher failed")
        let settingsRow = harnesses.state["harnesses"]?.arrayValue?.first { $0["id"]?.stringValue == "claude" }
        #expect(settingsRow?["problem"]?.stringValue == "`claude-wrapper --version` failed: exec: --: invalid option")
    }

    /// Installed is what acpmux's discovery lists, the list the model picker and Settings > Harnesses
    /// show; onboarding has no probe of its own. A health answer with no row for a listed harness, or a
    /// row with no path or version, never turns it into Install (Leo: "i saw "install" for claude and codex
    /// and it was a bit weird since they were already installed").
    @Test func aListedHarnessIsInstalledWhateverItsHealthSays() async {
        let (harnesses, _) = await make(health: """
        {"harnesses":[{"id":"codex","path":null,"version":null,"auth":"signedIn"}]}
        """)
        let rows = await harnesses.agentSignIns(recheck: false)
        #expect(rows.filter { $0.installed }.map(\.id) == ["claude", "codex", "gemini", "broken", "mine"])
        #expect(rows.filter { $0.installed }.count == 5)
        // Supported but not found: Install (under "More agents"); installed never offers it.
        #expect(rows.filter { !$0.installed }.map(\.id) == ["antigravity", "opencode", "pi"])
        #expect(rows.filter { !$0.installed }.allSatisfy { $0.installPage != nil && !$0.offersSignIn })
        #expect(rows.filter { $0.installed }.allSatisfy { !OnboardingAgent.installPages.keys.contains($0.id) || $0.offersSignIn || $0.auth == .signedIn })

        let (none, _) = await make(health: #"{"harnesses":[]}"#)
        let found = await none.agentSignIns(recheck: false)
        #expect(found.filter { $0.installed }.count == 5, "an empty health answer hides nothing the list has")
        #expect(found.first { $0.id == "claude" }?.offersSignIn == true)
    }

    /// acpmux lists no row for a CLI it neither has configured nor found: a missing Claude Code or
    /// Codex is still offered to install.
    @Test func aCliAcpmuxListsNoRowForIsStillOfferedToInstall() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-onboarding-norow-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
                                            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "claude", kind: "claude-stdio", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"claude","path":"/opt/homebrew/bin/claude","auth":"signedIn"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, _, _ in throw AcpmuxRPCError(code: -32601, message: "method not found") })
        let rows = await harnesses.agentSignIns(recheck: false)
        #expect(rows.map(\.id) == ["claude", "codex", "antigravity", "opencode", "pi"])
        #expect(rows.map(\.installed) == [true, false, false, false, false])
    }

    /// With no answer from the agents service (no acpmux, or a daemon that did not list), nothing
    /// says Claude Code or Codex is missing: the step offers no Install, which would only fail.
    @Test func noListAnswerOffersNoInstall() async {
        let health = Health(#"{"harnesses":[]}"#)
        health.listed = false
        let (unreachable, _) = await make(health: health)
        #expect(await unreachable.agentSignIns(recheck: false).isEmpty)

        let unavailable = SettingsHarnesses(environment: { nil }, fetch: { _ in [] }, fetchHealth: { _, _ in Data() },
                                            openTerminal: { _ in true },
                                            accountsCall: { _, _, _ in throw AcpmuxRPCError(code: -32601, message: "method not found") })
        #expect(await unavailable.agentSignIns(recheck: false).isEmpty)
    }

    /// A read that found Claude Code missing, then a refresh whose list failed: the service is not
    /// answering now, so the old answer offers no Install.
    @Test func aFailedListAfterAMissingAgentOffersNoInstall() async {
        let health = Health(#"{"harnesses":[{"id":"codex","path":"/opt/homebrew/bin/codex","auth":"signedIn"}]}"#)
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-onboarding-gone-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
                                            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in
                guard await health.listed else { throw AcpmuxRPCError(code: -32000, message: "daemon gone") }
                return [.init(id: "codex", kind: "acp", source: "path")]
            },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"codex","path":"/opt/homebrew/bin/codex","auth":"signedIn"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, _, _ in throw AcpmuxRPCError(code: -32601, message: "method not found") })
        #expect(await harnesses.agentSignIns(recheck: false).contains { !$0.installed })
        health.listed = false
        #expect(await !harnesses.agentSignIns(recheck: false).contains { !$0.installed })
    }

    /// Install runs `acpmux harness install ID --json` and answers acpmux's error message.
    @Test func installRunsTheHarnessInstallAndAnswersItsError() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-onboarding-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "acpmux")
        let argv = directory.appending(path: "argv")
        try """
        #!/bin/sh
        echo "$@" > '\(argv.path)'
        [ "$4" = codex ] && exit 0
        echo '{"error":{"message":"Claude Code did not install: offline. Install it from https://docs.anthropic.com/en/docs/claude-code/setup"}}' >&2
        exit 1
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let environment = AcpmuxEnvironment(executable: script, home: directory, socketPath: directory.appending(path: "a.sock").path,
                                            daemonArguments: [], childEnvironment: [:])
        let harnesses = SettingsHarnesses(environment: { environment }, fetch: { _ in [] }, fetchHealth: { _, _ in Data() },
                                          openTerminal: { _ in true },
                                          accountsCall: { _, _, _ in throw AcpmuxRPCError(code: -32601, message: "method not found") })
        #expect(await harnesses.installAgent("codex") == nil)
        #expect(try String(contentsOf: argv, encoding: .utf8) == "--json harness install codex\n")
        let failure = await harnesses.installAgent("claude")
        #expect(failure?.hasPrefix("Claude Code did not install: offline.") == true, "\(failure ?? "nil")")
        #expect(await harnesses.installAgent("gemini") != nil, "only Claude Code and Codex install")
    }

    /// A recheck with no answer shows sign-in as not checked, never the last check's states; a
    /// plain read with no answer keeps them.
    @Test func aFailedRecheckForgetsTheLastHealth() async {
        let health = Health("""
        {"harnesses":[
          {"id":"claude","path":"/opt/homebrew/bin/claude","version":"2.1.0","auth":"expired"},
          {"id":"codex","path":"/opt/homebrew/bin/codex","version":"0.50.0","auth":"signedIn"}
        ]}
        """)
        let (harnesses, _) = await make(health: health)
        #expect(await harnesses.agentSignIns(recheck: false).prefix(2).map(\.auth) == [.expired, .signedIn])
        health.answer = nil
        #expect(await harnesses.agentSignIns(recheck: false).prefix(2).map(\.auth) == [.expired, .signedIn])
        let rechecked = await harnesses.agentSignIns(recheck: true)
        #expect(rechecked.filter { $0.installed }.map(\.id) == ["claude", "codex", "gemini", "broken", "mine"])
        #expect(rechecked.allSatisfy { $0.auth == .unknown })
        #expect(harnesses.health.isEmpty)
    }

    /// A recheck whose harness list fails also leaves no sign-in state showing as current.
    @Test func aRecheckWithNoHarnessListForgetsTheLastHealth() async {
        let health = Health(#"{"harnesses":[{"id":"codex","path":"/opt/homebrew/bin/codex","auth":"signedIn"}]}"#)
        let (harnesses, _) = await make(health: health)
        #expect(await harnesses.agentSignIns(recheck: false).first { $0.id == "codex" }?.auth == .signedIn)
        health.listed = false
        _ = await harnesses.agentSignIns(recheck: true)
        #expect(harnesses.health.isEmpty)
        #expect(!harnesses.healthAnswered)
    }

    @Test func aSignInThatOpensNoTerminalFails() async {
        let (harnesses, terminal) = await make(health: nil)
        _ = await harnesses.agentSignIns(recheck: false)
        terminal.opens = false
        #expect(!(await harnesses.signInAgent("codex")), "no terminal tab: the step must not say to finish signing in")
        #expect(terminal.lines.isEmpty)
    }

    /// The step reads health only: a signed-in Claude login's plan (`claude auth status`, which
    /// may read the login keychain) is Settings' to ask, never first-run onboarding's.
    @Test func theStepNeverAsksClaudeForItsPlan() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-onboarding-plan-\(UUID().uuidString)")
        let environment = AcpmuxEnvironment(executable: directory.appending(path: "acpmux"), home: directory,
                                            socketPath: directory.appending(path: "a.sock").path, daemonArguments: [], childEnvironment: [:])
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let accounts = Data("""
        {"accounts":[{"id":"claude-login","family":"claude","name":"Claude Code login","home":null,"shadowOf":null,
          "signedIn":true,"plan":null,"email":null,"enabled":true,"builtin":true}]}
        """.utf8)
        let harnesses = SettingsHarnesses(environment: { environment },
            fetch: { _ in [.init(id: "claude", kind: "claude-stdio", source: "path")] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[{"id":"claude","path":"/opt/homebrew/bin/claude","auth":"signedIn"}]}"#.utf8) },
            openTerminal: { _ in true },
            accountsCall: { _, method, _ in method == .accounts ? accounts : Data("{}".utf8) },
            claudeStatus: { _, _ in
                asked.withLock { $0 += 1 }
                return Data(#"{"loggedIn":true,"subscriptionType":"max"}"#.utf8)
            })
        let rows = await harnesses.agentSignIns(recheck: true)
        #expect(rows.filter(\.installed).map(\.auth) == [.signedIn])
        #expect(asked.withLock { $0 } == 0, "onboarding ran claude auth status")
    }

    @Test func signInTypesTheHarnessLoginAndRefusesATerminalProfile() async {
        let (harnesses, terminal) = await make(health: nil)
        _ = await harnesses.agentSignIns(recheck: false)
        #expect(await harnesses.signInAgent("codex"))
        #expect(terminal.lines.count == 1)
        #expect(terminal.lines.first?.hasSuffix("'harness' 'login' '--' 'codex'") == true)
        #expect(!(await harnesses.signInAgent("shell")), "a terminal profile has no sign-in")
        #expect(terminal.lines.count == 1)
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
