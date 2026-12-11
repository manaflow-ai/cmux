import Foundation
import Testing
@testable import CmuxNextBrowser

/// #77105: a profile whose `Local State` was lost (a crash or an interrupted update) but whose `Cookies`
/// database is still on disk is not a fresh profile. `CEFKeychainMigration.hasProfile` says so, so the keychain
/// step never treats persisted cookies as "no data under any key".
@Suite struct CEFKeychainFallbackTests {
    @Test func existingProfileIsFoundByLocalStateOrAPersistedCookiesDatabase() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "cef-existing-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        #expect(!CEFKeychainMigration.hasProfile(root: base))

        // A Cookies file outside a Chromium profile directory does not count.
        let other = base.appending(path: "Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appending(path: "Cookies"))
        #expect(!CEFKeychainMigration.hasProfile(root: base))

        // A profile's Cookies database with no Local State (a crash lost it) still counts.
        let profile = base.appending(path: "Profile-8E5C0D1F-2B7A-4F3C-9A61-5D2E7B0C4A11")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: profile.appending(path: "Cookies"))
        #expect(CEFKeychainMigration.hasProfile(root: base))

        try FileManager.default.removeItem(at: profile.appending(path: "Cookies"))
        #expect(!CEFKeychainMigration.hasProfile(root: base))

        let defaultProfile = base.appending(path: "Default")
        try FileManager.default.createDirectory(at: defaultProfile, withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: defaultProfile.appending(path: "Cookies"))
        #expect(CEFKeychainMigration.hasProfile(root: base))

        try FileManager.default.removeItem(at: defaultProfile)
        try Data("{}".utf8).write(to: base.appending(path: "Local State"))
        #expect(CEFKeychainMigration.hasProfile(root: base))
    }
}
