import Foundation
import Testing
@testable import CmuxNextBrowser

/// The browser keeps Chromium's passkey-configuration feature enabled so iCloud Keychain remains
/// available on Macs without Touch ID. CEFShim replaces the synchronous Apple probe with a cache
/// filled off the main thread before Chromium initializes.
@MainActor @Suite struct CEFPasskeyProbeSwitchTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func theBrowserProcessKeepsThePasskeyConfigurationFeatureEnabled(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 37, bundleIdentifier: bundle, environment: [:])
        #expect(!switches.arguments.contains("disable-features=WebAuthnICloudKeychainUseDeviceConfiguredForPasskeys"))
    }

    @Test func noSwitchDisablesOrReplacesThePasskeyConfigurationFeature() {
        let switches = CEFSwitches.current(forkAPIVersion: 37, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(!switches.arguments.contains { $0.contains("WebAuthnICloudKeychainUseDeviceConfiguredForPasskeys") })
    }
}
