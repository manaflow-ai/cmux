import CmuxNextBrowserCore
import CmuxNextBrowserAutomation
@testable import CmuxNextBrowserHost
import Darwin
import Foundation
import os
import Testing

/// The provider stays on the main actor after its own dial (`ProviderConnection.dial`, a real socket).
///
/// cmux NIGHTLY 1.0.0-nightly.4782515747001 trapped about 6 s after every launch (#76652): the provider's link
/// cycle (`run(_:)`) went on on a cooperative thread after `try await dial(credentials)`, and the first main-actor
/// closure it reached (`AppBrowserHostTabs.followTabs`, started from the link since #76489) failed Swift's
/// isolation check. The dial was a closure in the default argument of the provider's public `init`. The compiler
/// copies such a closure into every module that calls the `init`, and the copy of a `nonisolated(nonsending)`
/// closure loses its hop back to the caller's actor (Swift 6.3.3 and 6.4.2, Debug and Release); the caller does
/// not hop either, because a `nonisolated(nonsending)` callee promises to return on the caller's actor.
///
/// This target is such a module: before the fix the provider it makes with the default dial reached its tab
/// source off the main thread, in Debug and in Release. An injected dial does not show it; the tests of #76489
/// never linked through the default one with a check on.
@MainActor @Suite(.timeLimit(.minutes(1))) struct BrowserHostProviderDialIsolationTests {
    @Test func theLinkCycleStaysOnTheMainActorAfterTheRealDial() async throws {
        let path = "/tmp/cmux-bh-iso-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = try StandInHost(listeningAt: path)
        let sources = IsolationProbeSources(socketPath: path)
        // No `dial:` argument: the provider's own dial, as the app makes it (`AppBrowserHost`).
        let provider = BrowserHostProvider(identity: ProviderIdentity(providerID: "test", installID: "test-install"),
                                           credentials: sources, tabs: sources, access: sources, driver: nil,
                                           relay: sources, marking: sources)
        let (acks, ackSeen) = AsyncStream.makeStream(of: Bool.self)
        provider.onAgentBundle = { _, _ in ackSeen.yield(pthread_main_np() != 0) }
        provider.start()
        try await host.accept()
        // The hello leaves after the provider took the source's tabs (`followTabs`), in the same turn of the cycle.
        let hello = try await host.next { if case .hello = $0 { true } else { false } }
        #expect(hello.tag == "hello")
        #expect(sources.followed.withLock { $0 } == [true], "the tab source was followed off the main thread after the dial")
        await host.send(.helloAck(agentBundle: "", agentBundleSHA: "sha"))
        var acked: Bool?
        for await onMain in acks {
            acked = onMain
            break
        }
        #expect(acked == true, "the cycle handled hello.ack off the main thread")
        #expect(provider.status == .connected)
        provider.stop()
        withExtendedLifetime(sources) {}
        await host.close()
    }
}

/// The provider's sources, with one tab. `followTabs` is the first main-actor work of a link after the dial: it
/// notes its thread, then runs the checks the nightly trapped in.
@MainActor
private final class IsolationProbeSources: ProviderCredentialsSource, ProviderTabSource, ProviderAccessSource, ProviderDevToolsRelay,
    ProviderAgentMarking {
    private let socketPath: String
    /// Whether each `followTabs` ran on the main thread. Behind a lock: before the fix it was written off the main actor.
    nonisolated let followed = OSAllocatedUnfairLock<[Bool]>(initialState: [])

    init(socketPath: String) { self.socketPath = socketPath }

    func providerCredentials() async -> ProviderCredentials? {
        // A suspension, as the app's source has (it asks the daemon).
        await Task.yield()
        return ProviderCredentials(socketPath: socketPath, secret: ProviderSecret("test-secret"), hostPID: getpid())
    }

    var providerTabs: [ProviderTab] {
        [ProviderTab(targetID: "tab-1", engine: .webkit, workspace: "w", profile: "default", url: "about:blank", title: "", visible: true)]
    }

    func followTabs(_ changed: @escaping @MainActor (ProviderTabDelta) -> Void) -> [ProviderListedTab] {
        let onMain = pthread_main_np() != 0
        followed.withLock { $0.append(onMain) }
        guard onMain else {
            // Off the main thread the checks below end the test process (the nightly's trap): fail with a message instead.
            Issue.record("followTabs ran off the main thread: the provider's cycle left the main actor at its dial")
            return []
        }
        MainActor.preconditionIsolated()
        // As `AppBrowserHostTabs.followTabs` does: a main-actor closure run by a function that is not isolated, so
        // Swift checks the closure's isolation when it starts (the check that failed in the nightly).
        return [0].flatMap { _ in providerTabs.map { ProviderListedTab(tab: $0, access: nil) } }
    }

    func access(forTab targetID: String) -> ProviderTabAccess {
        ProviderTabAccess(extensionHostAccess: false, userOverride: false, extensions: [])
    }

    func prepareRelay(targetID: String) async -> Bool { false }
    func startRelay(targetID: String, onMessage: @escaping (String) -> Void, onEnd: @escaping () -> Void) -> Bool { false }
    func send(targetID: String, message: String) -> CEFDevToolsRawSend { .noBrowser }
    func stopRelay(targetID: String) {}
    func agentWillDrive(targetID: String) {}
}
