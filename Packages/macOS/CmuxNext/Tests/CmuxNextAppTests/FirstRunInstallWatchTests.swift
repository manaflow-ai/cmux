import AppKit
@testable import CmuxNextOnboarding
import CmuxNextPages
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// First-run findings N5: Chief's Set Up card follows an agent install made anywhere (the folder watch), and a
/// signed-out reply's Sign In opens exactly one login. Split from ``FirstRunSetupTests`` (its file is at the size limit).
@MainActor @Suite(.serialized) struct FirstRunInstallWatchTests {
    func defaults() throws -> UserDefaults {
        let suite = "cmux-first-run-install-watch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private static let quiet = SetupCardEnvironment(account: { (true, nil) }, signInAccount: {}, cliState: { "installed" }, installCLI: { _ in },
                                                    openAgents: {})

    private func until(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        // test-only: waits for the model's async reads, bounded by the deadline
        while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// First-run findings N5 (2026-11-27): Claude Code installed from the terminal (the `curl … | bash` its `claude`
    /// hint prints) left Chief's card saying Install Claude Code until it was clicked. While an agent waits to be
    /// installed the model watches the folders installers write, so the install itself turns Install into Sign In.
    /// A fresh Mac has no `~/.local/bin` yet: its parent stands in until the installer makes it.
    @Test func anInstallMadeAnywhereTurnsTheChiefCardsInstallIntoSignIn() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cn-install-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appending(path: "local/bin")
        let setup = FirstRunSetup(defaults: try defaults(), skipsOnboarding: true)
        let missing = OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .unknown, installed: false)
        let source = MockAgentSignInSource(agents: [missing])
        let model = setup.agents(source: source)
        model.installFolders = [bin]
        defer { model.stop() }
        model.refresh(recheck: false)
        await until { model.loaded }
        #expect(setup.needsChiefAgent)
        let provider = SetupCardPageProvider(setup: setup, agents: source, environment: Self.quiet, forChief: true)
        defer { provider.stop() }
        #expect(provider.state["agents"]?.arrayValue?.first?["state"] == "missing")

        let reads = source.reads.count
        // acpmux reads its harness list at start and on a reload: a read alone still says missing (the VM, Nov 28).
        source.listedAfterReload = [OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .signedOut)]
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appending(path: "claude"))
        await until { model.agents.contains { $0.id == "claude" } }
        #expect(source.reads.count > reads, "the install was read with no click and no focus")
        #expect(provider.state["agents"]?.arrayValue?.first?["state"] == "signedOut", "Install became Sign In")
        #expect(setup.needsChiefAgent, "signed out still needs the card")
        #expect(source.reloads >= 1, "acpmux looked for the CLIs again before the read")
    }

    /// An install that lands while a read is in flight (the installer writes during the card's own first read, or
    /// during a focus refresh) is read once that read ends, not dropped: the card said Install until clicked.
    @Test func anInstallDuringAReadIsReadAfterIt() async throws {
        let setup = FirstRunSetup(defaults: try defaults(), skipsOnboarding: true)
        let missing = OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .unknown, installed: false)
        let source = MockAgentSignInSource(agents: [missing])
        let model = setup.agents(source: source)
        model.installFolders = []
        defer { model.stop() }
        model.refresh(recheck: false)
        await until { model.loaded }

        source.holdNextRead = true
        model.refresh(recheck: true)
        await until { source.heldRead != nil }
        source.listedAfterReload = [OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .signedOut)]
        model.installFolderChanged()
        source.heldRead?.resume()
        await until { model.agents.contains { $0.id == "claude" } }
        #expect(model.agents.map(\.id) == ["claude"], "the change seen during the read was read after it")
        #expect(source.reloads == 1)
    }

    /// The signed-out reply's Sign In (N5) runs Claude Code's login even when acpmux reads it as signed in (the turn
    /// just failed on its sign-in: an expired token acpmux cannot see), and a Sign In asked while an install runs never
    /// opens a second login after the install's own.
    @Test func aRepliesSignInAlwaysOpensOneLogin() async throws {
        let setup = FirstRunSetup(defaults: try defaults(), skipsOnboarding: true)
        let source = MockAgentSignInSource(agents: [OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .signedIn)])
        let model = setup.agents(source: source)
        model.installFolders = []
        defer { model.stop() }
        let signIn = try #require(setup.checkChiefAgent(source: source))
        #expect(setup.checkChiefAgent(source: source, here: false) == nil, "a Chief on its paired server gets no Sign In here")
        await until { model.loaded }
        signIn()
        await until { source.signIns == ["claude"] }
        #expect(source.signIns == ["claude"], "a signed-in read does not swallow the press")

        source.agents = [OnboardingAgent(id: "claude", name: "Claude Code", brand: "claude", auth: .unknown, installed: false)]
        model.refresh(recheck: true)
        await until { !model.loading && model.installable.contains { $0.id == "claude" } }
        source.holdNextRead = true
        signIn()
        model.install("claude")
        await until { source.signIns.count == 2 }
        source.heldRead?.resume()
        model.cameBack()
        model.refresh(recheck: true)
        await until { !model.loading }
        #expect(source.signIns == ["claude", "claude"], "the install's Sign In only, no second tab from the earlier press")
    }
}
