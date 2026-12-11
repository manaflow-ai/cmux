import Foundation

extension CEFRuntime {
    /// Gives Chromium cmux's own keychain item (`setKeychainItem`, the shim's `cmux_shim_set_keychain_item`) and
    /// returns whether it took it. Chromium never reads the real keychain without it: when the shim or fork has no
    /// such call, or refuses the item, `switches` turns to the mock keychain, because the shared default item is
    /// another app's whenever another Chromium made it first, and reading it shows macOS's keychain prompt. When
    /// `hasExistingProfile` is true, `mockKeychainUnavailable` is also set so Chromium reports the key temporarily
    /// unavailable (`IsEncryptionAvailable() == false`) and the fork's `cmux_cookies_keep_undecryptable` patch keeps
    /// every persisted cookie row on disk untouched instead of purging them under the mock `"peanuts"` key. A build
    /// already on the mock keychain (development bundles) sets nothing.
    nonisolated static func applyKeychainItem(
        _ item: CEFKeychainItem, to switches: inout CEFSwitches,
        hasExistingProfile: Bool = false,
        set: (@convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32)?
    ) -> Bool {
        guard !switches.useMockKeychain else { return false }
        let accepted = !CEFKeychainItem.isShared(service: item.service, account: item.account)
            && set.map { set in item.service.withCString { service in item.account.withCString { set(service, $0) } } } == 1
        if !accepted {
            switches.useMockKeychain = true
            if hasExistingProfile { switches.mockKeychainUnavailable = true }
        }
        return accepted
    }

    /// Turns `switches` to the mock keychain when the keychain step found no keychain (``CEFKeychainMigration/Outcome/noKeychain``)
    /// and returns whether it did. Chromium's first `SecItemAdd` there shows "Keychain Not Found" (Cancel, Help, Reset To
    /// Defaults) and waits for a person: on a fleet Mac running a throwaway copy in a fresh `HOME`, nobody ever answers.
    /// When `hasExistingProfile` is true, also sets `mockKeychainUnavailable` so existing real-keychain cookies stay
    /// untouched on disk instead of being purged by the mock key.
    nonisolated static func applyNoKeychain(
        _ outcome: CEFKeychainMigration.Outcome?, to switches: inout CEFSwitches,
        hasExistingProfile: Bool = false
    ) -> Bool {
        guard outcome == .noKeychain, !switches.useMockKeychain else { return false }
        switches.useMockKeychain = true
        if hasExistingProfile { switches.mockKeychainUnavailable = true }
        return true
    }

    /// Guards a real-keychain launch with an existing profile against Chromium 159's
    /// `KeychainKeyProviderUserDataDirProtection` key-tag flip (`"v10"` -> `"v11"`). When `CrProductDirName` in
    /// `Info.plist` is missing or does not match `storage.root`, Chromium 159 treats `DIR_USER_DATA` as non-default,
    /// activates `"v11"` (`IsEncryptionAvailable() == true`), and purges every existing `"v10"` cookie on load.
    /// Failing safe to `useMockKeychain` + `mockKeychainUnavailable` keeps `IsEncryptionAvailable()` false so the
    /// fork preserves every persisted cookie row on disk untouched until a properly stamped bundle runs.
    /// Returns `true` when the guard tripped.
    nonisolated static func applyDefaultDataDirGuard(
        matchesDefaultUserDataDirectory: Bool,
        hasExistingProfile: Bool,
        to switches: inout CEFSwitches
    ) -> Bool {
        guard !switches.useMockKeychain, hasExistingProfile, !matchesDefaultUserDataDirectory else { return false }
        switches.useMockKeychain = true
        switches.mockKeychainUnavailable = true
        return true
    }
}
