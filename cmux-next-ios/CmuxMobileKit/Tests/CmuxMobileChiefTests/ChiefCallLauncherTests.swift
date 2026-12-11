import Foundation
import Testing
@testable import CmuxMobileChief
import CmuxMobileModel

/// Every Call entry point names its Chief; the launcher hands it to the shell unchanged.
@MainActor
@Suite struct ChiefCallLauncherTests {
    @MainActor final class Calls {
        var chiefs: [ChiefSession?] = []
    }

    static func chief(_ id: String) -> ChiefSession {
        ChiefSession(backend: ChiefOfflineBackend(), identity: ChiefIdentity(chiefID: id))
    }

    @Test func aCallGoesToTheChiefNamed() {
        let launcher = ChiefCallLauncher(isEnabled: { true })
        let calls = Calls()
        launcher.handler = { calls.chiefs.append($0) }
        let atlas = Self.chief("agent_atlas")
        launcher.call(atlas)
        launcher.call()
        #expect(calls.chiefs.count == 2)
        #expect(calls.chiefs.first.flatMap { $0 } === atlas)
        #expect(calls.chiefs.last.flatMap { $0 } == nil, "no Chief named: the default Chief")
    }

    /// A cold launch: the call waits for the shell and keeps its Chief.
    @Test func aCallAskedBeforeTheShellKeepsItsChief() {
        let launcher = ChiefCallLauncher(now: { Date(timeIntervalSince1970: 1_000) }, isEnabled: { true })
        let atlas = Self.chief("agent_atlas")
        launcher.call(atlas)
        let calls = Calls()
        launcher.handler = { calls.chiefs.append($0) }
        #expect(calls.chiefs.count == 1)
        #expect(calls.chiefs.first.flatMap { $0 } === atlas)
    }

    /// Calls are hidden for v1 (UnfinishedFeature.chiefCalls): no entry point starts one, now or
    /// after the shell comes up.
    @Test func noCallStartsWhileCallsAreHidden() {
        let launcher = ChiefCallLauncher(now: { Date(timeIntervalSince1970: 1_000) }, isEnabled: { false })
        launcher.call(Self.chief("agent_atlas"))
        let calls = Calls()
        launcher.handler = { calls.chiefs.append($0) }
        launcher.call()
        #expect(calls.chiefs.isEmpty)
    }

    /// Calls are hidden by default in every build.
    @Test func callsAreHiddenByDefault() {
        let defaults = UserDefaults(suiteName: "chief-calls-\(UUID())")!
        #expect(!UnfinishedFeature.chiefCalls.isEnabled(in: defaults))
    }
}
