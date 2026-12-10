import AppKit
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import Testing

/// Meet Chief's harness setup (outputs/2026-12-09-chief-onboarding-harnesses, A Tiles): acpmux's readiness on the
/// cards, Continue waiting for a signed-in pick, the install and its sign-in, and a pasted code or key.
@MainActor @Suite(.serialized) struct ChiefOnboardingSetupTests {
    /// The harness step's setup with no daemon: each answer as set, each call recorded.
    @MainActor final class Setup: ChiefOnboardingSetup {
        var setups: [String: ChiefHarnessSetup] = [:]
        var installFailure: String?
        var start: ChiefSignInStart = .started(loginId: "login-1", code: nil, pastesCode: false)
        /// The code that signs in; any other pasted code is wrong.
        var goodCode = "good"
        var calls: [String] = []

        func chiefSetups() async -> [String: ChiefHarnessSetup]? { setups }

        func chiefInstall(_ harness: String) async -> String? {
            calls.append("install \(harness)")
            if installFailure == nil { setups[harness]?.state = "signInRequired" }
            return installFailure
        }

        func chiefSignIn(_ harness: String, way: String) async -> ChiefSignInStart {
            calls.append("signIn \(harness) \(way)")
            return start
        }

        func chiefSignInFinish(_ loginId: String, code: String?) async -> Bool? {
            calls.append("finish \(code ?? "-")")
            // A wrong code ends the sign-in, as acpmux's does (the CLI exits).
            if let code, code != goodCode { return false }
            for (id, setup) in setups where setup.state == "signInRequired" { setups[id]?.state = "ready" }
            return true
        }

        func chiefSignInCancel(_ loginId: String) async { calls.append("cancel") }

        func chiefSaveKey(_ harness: String, key: String) async -> String? {
            calls.append("key \(harness)")
            setups[harness]?.state = "ready"
            return nil
        }
    }

    /// A brain on `harness` that takes every write.
    final class Brain: HomeChiefEngineSource, @unchecked Sendable {
        var harness: String
        init(harness: String) { self.harness = harness }
        var isLocal: Bool { true }
        var place: String? { nil }
        func read() async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
            HomeChiefSnapshot(harness: harness, model: nil, effort: nil, avatar: nil, turns: [])
        }
        func set(_ fields: [String: String?]) async throws(HomeChiefEngineError) -> HomeChiefSnapshot {
            if case let value?? = fields["harness"] { harness = value }
            return try await read()
        }
    }

    static func fourHarnesses() -> [String: ChiefHarnessSetup] {
        ["claude": .init(state: "ready", label: "alex@example.com", ways: ["browser", "token", "key"]),
         "codex": .init(state: "signInRequired", ways: ["browser", "device", "key"]),
         "antigravity": .init(state: "notInstalled", ways: ["browser", "key"]),
         "opencode": .init(state: "notInstalled", ways: ["key"])]
    }

    func chief(_ setup: Setup, on harness: String) async -> HomeChiefOnboardingChief {
        let chief = HomeChiefOnboardingChief(source: Brain(harness: harness), rename: { _ in nil }, setup: setup)
        await chief.refresh().value
        await until { chief.engine?.setups.count == setup.setups.count }
        return chief
    }

    /// The card offers a browser or device sign-in, and a key only where the key is the harness's own sign-in.
    @Test func readinessFillsTheCardsAndOnlyAReadyPickContinues() async {
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        let chief = await chief(setup, on: "codex")
        let engine = chief.engine
        #expect(engine?.setups["claude"]?.state == .ready && engine?.setups["claude"]?.label == "alex@example.com")
        #expect(engine?.setups["claude"]?.ways == ["browser"])
        #expect(engine?.setups["codex"]?.ways == ["browser", "device"])
        #expect(engine?.setups["antigravity"]?.ways == ["browser"])
        #expect(engine?.setups["opencode"]?.ways == ["key"])
        #expect(engine?.isReady("claude") == true && engine?.isReady("codex") == false && engine?.isReady("opencode") == false)
        // A harness acpmux does not report (an older acpmux) stays as before: ready.
        #expect(engine?.isReady("muse") == true)
    }

    /// A Chief on a Claude route of its own (`claude-sr2`) shows the Claude card ready with no Claude Code sign-in,
    /// and Continue does not wait: the route brings its own sign-in. Plain `claude` still waits for one.
    @Test func aClaudeRouteNeedsNoClaudeSignIn() async {
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        setup.setups["claude"]?.state = "signInRequired"
        let routed = await chief(setup, on: "claude-sr2")
        #expect(routed.currentHarness == "claude")
        #expect(routed.engine?.setups["claude"]?.state == .ready && routed.engine?.isReady("claude") == true)
        #expect(routed.engine?.isReady("codex") == false)
        let plain = await chief(setup, on: "claude")
        #expect(plain.engine?.isReady("claude") == false)
    }

    /// Every card that is not ready says a grey "Set up", installed or not: there is no "Get" and no yellow.
    @Test func theCardsShowReadyOrSignInAndContinueWaits() async {
        _ = NSApplication.shared
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        let chief = await chief(setup, on: "opencode")
        var state = HomeChiefOnboardingState(step: .harness, index: 1, count: 3, mode: .bypass, canChooseMode: true, modeManaged: false,
                                             autoRoute: false, writeFailed: false, engine: chief.engine)
        state.chiefName = "Chief"
        let card = HomeChiefOnboardingCard()
        card.apply(state)
        #expect(card.tiles.map(\.setupState) == [.ready, .setUp, .setUp, .setUp])
        #expect(card.tiles.compactMap { $0.accessibilityValue() as? String }
            == [HomeChiefOnboardingStrings.stateReady] + Array(repeating: HomeChiefOnboardingStrings.stateSetUp, count: 3))
        #expect(!card.setupView.isHidden && card.modelPopup.isHidden && !card.primary.isEnabled)
        // A typed answer naming a harness that is not set up picks it and stays on the step, as Continue does.
        var clicks: [HomeChiefOnboardingAction] = []
        card.onAction = { clicks.append($0) }
        _ = card.takeAnswer("codex")
        #expect(clicks == [.harness("codex")])

        state.engine?.setups["opencode"]?.state = .ready
        card.apply(state)
        #expect(card.setupView.isHidden && card.primary.isEnabled)
    }

    /// An install's browser sign-in starts by itself, and the pick takes once it signed in.
    @Test func anInstallStartsItsSignInByItself() async {
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        setup.setups["codex"]?.state = "notInstalled"
        let chief = await chief(setup, on: "codex")
        chief.install("codex")
        await until { chief.engine?.setups["codex"]?.state == .ready && chief.engine?.activity == nil }
        #expect(setup.calls == ["install codex", "signIn codex browser", "finish -"])

        chief.pickWay("codex", "device")
        #expect(chief.engine?.way(for: "codex") == "device")
    }

    /// A key's harness waits for its key after the install, and the key signs it in.
    @Test func openCodeWaitsForItsKey() async {
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        let chief = await chief(setup, on: "opencode")
        chief.install("opencode")
        await until { chief.engine?.setups["opencode"]?.state == .signInRequired }
        #expect(setup.calls == ["install opencode"] && chief.engine?.activity == nil)
        chief.saveKey("opencode", "sk-test")
        await until { chief.engine?.setups["opencode"]?.state == .ready }
        #expect(setup.calls.last == "key opencode" && chief.engine?.activity == nil)
    }

    /// A sign-in whose page shows a code waits for it; a wrong code ends it, and Try again starts a new one.
    @Test func aPastedCodeSignsIn() async {
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        setup.setups["claude"]?.state = "signInRequired"
        setup.start = .started(loginId: "login-2", code: nil, pastesCode: true)
        let chief = await chief(setup, on: "claude")
        chief.signIn("claude")
        await until { chief.engine?.activity == .enteringCode("claude", failed: false) }
        chief.submitCode("claude", "bad")
        await until { chief.engine?.activity == .failed("claude", message: "") }
        chief.signIn("claude")
        await until { chief.engine?.activity == .enteringCode("claude", failed: false) }
        chief.submitCode("claude", "good")
        await until { chief.engine?.setups["claude"]?.state == .ready && chief.engine?.activity == nil }
        #expect(setup.calls == ["signIn claude browser", "finish bad", "signIn claude browser", "finish good"])
    }

    /// An install that fails (offline) says why, and Try again runs it again; Cancel stops a sign-in.
    @Test func aFailedInstallSaysWhyAndCancelStops() async {
        let setup = Setup()
        setup.setups = Self.fourHarnesses()
        setup.installFailure = "could not reach the installer"
        let chief = await chief(setup, on: "antigravity")
        chief.install("antigravity")
        await until { chief.engine?.activity == .failed("antigravity", message: "could not reach the installer") }

        setup.setups["claude"]?.state = "signInRequired"
        setup.start = .started(loginId: "login-3", code: nil, pastesCode: true)
        chief.signIn("claude")
        await until { chief.engine?.activity == .enteringCode("claude", failed: false) }
        chief.cancelSetup()
        await until { setup.calls.last == "cancel" }
        #expect(chief.engine?.activity == nil)
    }
}

@MainActor private func until(_ condition: () -> Bool) async {
    for _ in 0..<5000 where !condition() { await Task.yield() }
    #expect(condition())
}
