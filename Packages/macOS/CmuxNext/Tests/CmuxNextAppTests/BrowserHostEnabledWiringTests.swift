import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextBrowserHost
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// `browser.enabled = false` at launch dials no browser host; turning the setting on dials once;
/// turning it off again stops the provider and a daemon reconnect while off does not reconnect
/// it; turning it back on dials again.
@MainActor @Suite(.serialized) struct BrowserHostEnabledWiringTests {
    @MainActor
    private final class RecordingCredentials: ProviderCredentialsSource {
        private(set) var requests = 0
        func providerCredentials() async -> ProviderCredentials? {
            requests += 1
            return nil
        }
    }

    @Test func providerFollowsBrowserEnabledAcrossLaunchToggleAndDaemonReconnect() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "browser-host-enabled-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "cmux.json")
        try Data(#"{"browser":{"enabled":false}}"#.utf8).write(to: url)
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        try #require(settings.snapshot.linkRouting.browserEnabled == false)
        services.settings = settings

        let credentials = RecordingCredentials()
        let host = AppBrowserHost(services: services, installID: "test-install", credentials: credentials)
        host.start()
        await pause()
        #expect(credentials.requests == 0, "browser disabled at launch: the provider dialed the host")
        #expect(host.provider.status == .idle)

        try Data(#"{"browser":{"enabled":true}}"#.utf8).write(to: url)
        await settings.reload()
        await until { credentials.requests == 1 }
        #expect(credentials.requests == 1, "enabling the browser did not dial the host")

        try Data(#"{"browser":{"enabled":false}}"#.utf8).write(to: url)
        await settings.reload()
        await until { host.provider.suspended }
        #expect(host.provider.status == .idle)

        // A daemon reconnect (the app's connection watcher) while the browser is off stays idle.
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(
            #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g2"}"#.utf8))
        services.daemon.store.noteHandshake(identity)
        services.daemon.store.connectionState = .connected(identity)
        await pause()
        #expect(credentials.requests == 1, "a disabled browser reconnected after the daemon reconnected")
        #expect(host.provider.status == .idle)

        try Data(#"{"browser":{"enabled":true}}"#.utf8).write(to: url)
        await settings.reload()
        await until { credentials.requests == 2 }
        #expect(credentials.requests == 2, "re-enabling the browser did not dial the host")
        #expect(!host.provider.suspended)
    }

    private func pause() async {
        for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func until(_ condition: () -> Bool, within timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
