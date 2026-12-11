import Foundation
import Testing
@testable import CmuxNextBrowser

/// Regression coverage for #77105: a real-keychain launch with persisted cookies on disk must never fall back to
/// a different working encryption key (the mock `"peanuts"` key or Chromium 159's `"v11"` non-default-dir key),
/// because `IsEncryptionAvailable() == true` under the wrong key causes `SQLitePersistentCookieStore` to purge
/// every persisted cookie row on load. Pairing `--use-mock-keychain` with `--cmux-mock-keychain-unavailable`
/// makes `IsEncryptionAvailable()` false so the fork's `cmux_cookies_keep_undecryptable` patch preserves every
/// cookie on disk until the next healthy launch.
@Suite(.serialized) struct CEFKeychainFallbackTests {
    private nonisolated(unsafe) static var setCalls = 0
    private static let accept: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _ in
        setCalls += 1
        return 1
    }
    private static let refuse: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _ in
        setCalls += 1
        return 0
    }

    // MARK: Switch emission

    @Test func mockKeychainUnavailableSwitchRequiresUseMockKeychain() {
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        switches.mockKeychainUnavailable = true
        #expect(!switches.arguments.contains("use-mock-keychain"))
        #expect(!switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))

        switches.useMockKeychain = true
        #expect(switches.arguments.contains("use-mock-keychain"))
        #expect(switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))

        switches.mockKeychainUnavailable = false
        #expect(switches.arguments.contains("use-mock-keychain"))
        #expect(!switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))
    }

    // MARK: No-keychain fallback

    @Test func noKeychainOnExistingProfileMarksMockKeychainUnavailable() {
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(CEFRuntime.applyNoKeychain(.noKeychain, to: &switches, hasExistingProfile: true))
        #expect(switches.useMockKeychain)
        #expect(switches.mockKeychainUnavailable)
        #expect(switches.arguments.contains("use-mock-keychain"))
        #expect(switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))
    }

    @Test func noKeychainOnFreshProfileKeepsMockKeychainAvailable() {
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(CEFRuntime.applyNoKeychain(.noKeychain, to: &switches, hasExistingProfile: false))
        #expect(switches.useMockKeychain)
        #expect(!switches.mockKeychainUnavailable)
        #expect(switches.arguments.contains("use-mock-keychain"))
        #expect(!switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))
    }

    @Test func noKeychainDoesNotAffectDevelopmentMockKeychainBuild() {
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.debug.tag", environment: [:])
        #expect(!CEFRuntime.applyNoKeychain(.noKeychain, to: &switches, hasExistingProfile: true))
        #expect(switches.useMockKeychain)
        #expect(!switches.mockKeychainUnavailable)
    }

    // MARK: Keychain item refusal fallback

    @Test func refusedKeychainItemOnExistingProfilePreservesCookiesAsKeyUnavailable() {
        Self.setCalls = 0
        let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: item.account, environment: [:])
        #expect(!CEFRuntime.applyKeychainItem(item, to: &switches, hasExistingProfile: true, set: Self.refuse))
        #expect(Self.setCalls == 1)
        #expect(switches.useMockKeychain)
        #expect(switches.mockKeychainUnavailable)
        #expect(switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))
    }

    @Test func missingKeychainSetterOnExistingProfilePreservesCookiesAsKeyUnavailable() {
        let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
        var switches = CEFSwitches.current(forkAPIVersion: 24, bundleIdentifier: item.account, environment: [:])
        #expect(!CEFRuntime.applyKeychainItem(item, to: &switches, hasExistingProfile: true, set: nil))
        #expect(switches.useMockKeychain)
        #expect(switches.mockKeychainUnavailable)
        #expect(switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))
    }

    @Test func acceptedKeychainItemOnExistingProfileStaysOnRealKeychain() {
        Self.setCalls = 0
        let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: item.account, environment: [:])
        #expect(CEFRuntime.applyKeychainItem(item, to: &switches, hasExistingProfile: true, set: Self.accept))
        #expect(Self.setCalls == 1)
        #expect(!switches.useMockKeychain)
        #expect(!switches.mockKeychainUnavailable)
    }

    @Test func refusedKeychainItemOnFreshProfileKeepsMockKeychainAvailable() {
        Self.setCalls = 0
        let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: item.account, environment: [:])
        #expect(!CEFRuntime.applyKeychainItem(item, to: &switches, hasExistingProfile: false, set: Self.refuse))
        #expect(switches.useMockKeychain)
        #expect(!switches.mockKeychainUnavailable)
    }

    // MARK: CrProductDirName default user data directory guard

    @Test(arguments: [
        "com.cmuxterm.app",
        "com.cmuxterm.app.next",
        "com.cmuxterm.app.nightly",
        "com.cmuxterm.app.nightly.cmux-next",
        "com.cmuxterm.app.rc",
    ])
    func storageMatchesMatchingCrProductDirName(bundle: String) {
        let support = URL(filePath: "/Users/example/Library/Application Support", directoryHint: .isDirectory)
        let storage = CEFProfileStorage(root: support.appending(path: bundle).appending(path: "Chromium"))
        #expect(storage.matchesDefaultUserDataDirectory(crProductDirName: "\(bundle)/Chromium", applicationSupport: support))
        #expect(storage.matchesDefaultUserDataDirectory(crProductDirName: "\(bundle)/Chromium/", applicationSupport: support))
    }

    @Test(arguments: [
        nil as String?,
        "",
        "Chromium",
        "$(PRODUCT_BUNDLE_IDENTIFIER)/Chromium",
        "com.cmuxterm.app/Chromium",
        "/Users/example/Library/Application Support/com.cmuxterm.app.nightly/Chromium",
        "../Application Support/com.cmuxterm.app.nightly/Chromium",
    ])
    func storageRejectsMissingOrMismatchedCrProductDirName(dirName: String?) {
        let support = URL(filePath: "/Users/example/Library/Application Support", directoryHint: .isDirectory)
        let storage = CEFProfileStorage(root: support.appending(path: "com.cmuxterm.app.nightly/Chromium"))
        #expect(!storage.matchesDefaultUserDataDirectory(crProductDirName: dirName, applicationSupport: support))
    }

    @Test func mismatchedCrProductDirNameOnExistingProfileTripsGuardAndSkipsRealKeychain() {
        Self.setCalls = 0
        let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
        var switches = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: item.account, environment: [:])
        #expect(CEFRuntime.applyDefaultDataDirGuard(
            matchesDefaultUserDataDirectory: false, hasExistingProfile: true, to: &switches
        ))
        #expect(switches.useMockKeychain)
        #expect(switches.mockKeychainUnavailable)
        #expect(switches.arguments.contains("use-mock-keychain"))
        #expect(switches.arguments.contains(CEFSwitches.mockKeychainUnavailableSwitch))
        // Once tripped, Chromium is never handed the real keychain item either.
        #expect(!CEFRuntime.applyKeychainItem(item, to: &switches, hasExistingProfile: true, set: Self.accept))
        #expect(Self.setCalls == 0)
    }

    @Test func matchingCrProductDirNameOrFreshProfileOrDevBuildDoesNotTripGuard() {
        var matching = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(!CEFRuntime.applyDefaultDataDirGuard(
            matchesDefaultUserDataDirectory: true, hasExistingProfile: true, to: &matching
        ))
        #expect(!matching.useMockKeychain && !matching.mockKeychainUnavailable)

        var fresh = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(!CEFRuntime.applyDefaultDataDirGuard(
            matchesDefaultUserDataDirectory: false, hasExistingProfile: false, to: &fresh
        ))
        #expect(!fresh.useMockKeychain && !fresh.mockKeychainUnavailable)

        var dev = CEFSwitches.current(forkAPIVersion: 52, bundleIdentifier: "com.cmuxterm.app.debug.tag", environment: [:])
        #expect(!CEFRuntime.applyDefaultDataDirGuard(
            matchesDefaultUserDataDirectory: false, hasExistingProfile: true, to: &dev
        ))
        #expect(dev.useMockKeychain && !dev.mockKeychainUnavailable)
    }

    // MARK: Existing profile detection (including crash-missing Local State)

    @Test func detectExistingProfileFindsLocalStateOrPersistedCookiesDatabase() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "cef-existing-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        #expect(!CEFLaunchPrep.detectExistingProfile(in: base, fileManager: .default))

        // Unrelated directory with a Cookies file does not count as a Chromium profile.
        let other = base.appending(path: "Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appending(path: "Cookies"))
        #expect(!CEFLaunchPrep.detectExistingProfile(in: base, fileManager: .default))

        // Persisted profile Cookies database without Local State (e.g. crash lost Local State) still counts.
        let profile = base.appending(path: "Profile-8E5C0D1F-2B7A-4F3C-9A61-5D2E7B0C4A11")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: profile.appending(path: "Cookies"))
        #expect(CEFLaunchPrep.detectExistingProfile(in: base, fileManager: .default))

        // Removing the Cookies file returns to false until Local State or Default/Cookies exists.
        try FileManager.default.removeItem(at: profile.appending(path: "Cookies"))
        #expect(!CEFLaunchPrep.detectExistingProfile(in: base, fileManager: .default))

        let defaultProfile = base.appending(path: "Default")
        try FileManager.default.createDirectory(at: defaultProfile, withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: defaultProfile.appending(path: "Cookies"))
        #expect(CEFLaunchPrep.detectExistingProfile(in: base, fileManager: .default))

        try FileManager.default.removeItem(at: defaultProfile)
        try Data("{}".utf8).write(to: base.appending(path: "Local State"))
        #expect(CEFLaunchPrep.detectExistingProfile(in: base, fileManager: .default))
    }

    @Test func keychainMigrationRecognizesPersistedCookiesEvenWhenLocalStateWasLostInCrash() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "cef-migration-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let profile = base.appending(path: "Profile-8E5C0D1F-2B7A-4F3C-9A61-5D2E7B0C4A11")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: profile.appending(path: "Cookies"))
        #expect(CEFKeychainMigration.hasProfile(root: base, fileManager: .default))
    }

    // MARK: Initialization ordering guard

    @Test func failSafeGuardsRunBeforeKeychainItemAndCefInitialize() throws {
        let runtimePath = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/CmuxNextBrowser/CEF/CEFRuntime.swift")
        let runtime = try String(contentsOf: runtimePath, encoding: .utf8)
        let noKeychain = try #require(runtime.range(of: "Self.applyNoKeychain(keychainOutcome"))
        let dataDirGuard = try #require(runtime.range(of: "Self.applyDefaultDataDirGuard("))
        let applyItem = try #require(runtime.range(of: "Self.applyKeychainItem(keychainItem, to: &switchSet"))
        let switches = try #require(runtime.range(of: "let switches = switchSet.arguments"))
        let initialize = try #require(runtime.range(of: "shim.initialize("))
        #expect(noKeychain.lowerBound < dataDirGuard.lowerBound)
        #expect(dataDirGuard.lowerBound < applyItem.lowerBound)
        #expect(applyItem.lowerBound < switches.lowerBound)
        #expect(switches.lowerBound < initialize.lowerBound)
    }
}
