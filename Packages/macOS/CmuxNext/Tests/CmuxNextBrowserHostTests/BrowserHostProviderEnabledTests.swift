import CmuxNextBrowser
import CmuxNextBrowserAutomation
@testable import CmuxNextBrowserHost
import Darwin
import Foundation
import Testing

/// `browser.enabled = false` stops the browser host provider; while it is stopped a daemon
/// reconnect (`credentialsChanged()`) must not bring it back, and `resume()` (the setting
/// turned back on) dials it again.
@MainActor @Suite(.timeLimit(.minutes(1))) struct BrowserHostProviderEnabledTests {
    @Test func stoppedProviderStaysIdleAcrossCredentialsChangesUntilResumed() async throws {
        let path = "/tmp/cmux-bh-enabled-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = try StandInHost(listeningAt: path)
        let sources = EnabledProbeSources(socketPath: path)
        let provider = BrowserHostProvider(identity: ProviderIdentity(providerID: "test", installID: "test-install"),
                                           credentials: sources, tabs: sources, access: sources, driver: nil,
                                           relay: sources, marking: sources)
        provider.start()
        try await host.accept()
        let hello = try await host.next { if case .hello = $0 { true } else { false } }
        #expect(hello.tag == "hello")
        await host.send(.helloAck(agentBundle: "", agentBundleSHA: "sha"))
        await until { provider.status == .connected }
        #expect(provider.status == .connected)
        #expect(sources.requests == 1)

        provider.stop()
        #expect(provider.status == .idle)
        #expect(provider.suspended)

        // A daemon reconnect while the browser is off asks for no credentials and opens no link.
        provider.credentialsChanged()
        await pause()
        #expect(sources.requests == 1, "a stopped provider asked for credentials again")
        #expect(provider.status == .idle)

        provider.resume()
        await until { sources.requests == 2 }
        #expect(sources.requests == 2, "resume did not dial the browser host again")
        #expect(!provider.suspended)
        try await host.accept()
        await until { provider.status == .connected }
        #expect(provider.status == .connected)
        provider.stop()
        withExtendedLifetime(sources) {}
        await host.close()
    }

    private func pause() async {
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func until(_ condition: () -> Bool, within timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
private final class EnabledProbeSources: ProviderCredentialsSource, ProviderTabSource, ProviderAccessSource, ProviderDevToolsRelay,
    ProviderAgentMarking {
    private let socketPath: String
    private(set) var requests = 0

    init(socketPath: String) { self.socketPath = socketPath }

    func providerCredentials() async -> ProviderCredentials? {
        requests += 1
        return ProviderCredentials(socketPath: socketPath, secret: ProviderSecret("test-secret"), hostPID: getpid())
    }

    var providerTabs: [ProviderTab] { [] }

    func access(forTab targetID: String) -> ProviderTabAccess {
        ProviderTabAccess(extensionHostAccess: false, userOverride: false, extensions: [])
    }

    func prepareRelay(targetID: String) async -> Bool { false }
    func startRelay(targetID: String, onMessage: @escaping (String) -> Void, onEnd: @escaping () -> Void) -> Bool { false }
    func send(targetID: String, message: String) -> CEFDevToolsRawSend { .noBrowser }
    func stopRelay(targetID: String) {}
    func agentWillDrive(targetID: String) {}
}
