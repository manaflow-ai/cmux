import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The test host's own settings-file store must not load the developer's
/// cmux.json. That store reapplies its file after every defaults change and
/// restores keys it does not set, which undid values that settings-file tests
/// had just applied whenever the developer's file set anything.
@Suite("App-host settings file")
struct AppHostSettingsFileIsolationTests {
    @Test @MainActor
    func hostSettingsStoreDoesNotReadTheUsersSettingsFile() {
        let userPaths = [
            CmuxSettingsFileStore.defaultPrimaryPath,
            CmuxSettingsFileStore.defaultFallbackPath,
            CmuxSettingsFileStore.defaultApplicationSupportFallbackPath,
        ].compactMap { $0 }
        let activePath = KeyboardShortcutSettings.settingsFileStore.activeSourcePath
        #expect(!userPaths.contains(activePath ?? ""), "host store reads \(activePath ?? "nothing")")
    }

    @Test
    func onlyATestProcessGetsAPrivateSettingsFile() {
        let temporaryDirectory = URL(fileURLWithPath: "/private/tmp/cmux-test", isDirectory: true)
        #expect(
            TestProcessDefaults.isolatedSettingsFilePath(
                domainName: "com.example.app.xctest.42",
                temporaryDirectory: temporaryDirectory
            ) == "/private/tmp/cmux-test/com.example.app.xctest.42/cmux.json"
        )
        #expect(
            TestProcessDefaults.isolatedSettingsFilePath(
                domainName: nil,
                temporaryDirectory: temporaryDirectory
            ) == nil
        )
    }
}
