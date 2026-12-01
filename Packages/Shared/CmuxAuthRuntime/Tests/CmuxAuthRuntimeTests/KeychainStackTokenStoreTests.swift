import Foundation
#if canImport(Security)
import Security
#endif
import Testing
@testable import CmuxAuthRuntime

@Suite(.serialized)
struct KeychainStackTokenStoreTests {
    #if canImport(Security)
    /// Whether this process can write the login keychain and read the item back. A CI step on a
    /// host with no GUI login session gets -60008 (errAuthorizationInternal)
    /// from every SecItemAdd, so the test runs only where a keychain exists
    /// (developer Macs, the GUI build host); it exercises the real keychain
    /// query scope, which an in-memory double would not.
    static let keychainWritable: Bool = writable {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "cmux-test-probe-\(UUID().uuidString)",
            kSecAttrAccount as String: "probe",
            kSecValueData as String: Data("probe".utf8),
            // The same attributes as the test's insert, and never a prompt:
            // a locked keychain without a GUI session fails instead of
            // waiting for a password dialog nobody can answer.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        let keys: Set<String> = [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String]
        let scope = query.filter { keys.contains($0.key) }
        var status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecSuccess {
            // A write is not enough: SecItemAdd writes the user's default keychain and lookups read
            // the user's search list. On a runner whose default is not in its search list (a CI
            // Mac workspace with no job keychain, run 46382017116), the add succeeds and
            // every lookup returns -25300, so the test below failed on the keychain, not the store.
            var lookup = scope
            lookup[kSecReturnData as String] = true
            lookup[kSecMatchLimit as String] = kSecMatchLimitOne
            lookup[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var result: CFTypeRef?
            status = SecItemCopyMatching(lookup as CFDictionary, &result)
        }
        _ = SecItemDelete(scope as CFDictionary)
        return status
    }

    /// Whether `add` (a probe write and its cleanup) succeeds within `limit`. It runs on its
    /// own thread: a write that never returns (a locked keychain waiting in securityd) is left
    /// there, and the keychain counts as not writable.
    static func writable(within limit: DispatchTimeInterval = .seconds(5),
                         add: @escaping @Sendable () -> OSStatus) -> Bool {
        final class Outcome: @unchecked Sendable {
            let done = DispatchSemaphore(value: 0)
            var status: OSStatus = errSecNotAvailable
        }
        let outcome = Outcome()
        Thread.detachNewThread {
            outcome.status = add()
            outcome.done.signal()
        }
        // The semaphore orders the write of `status` before this read.
        guard outcome.done.wait(timeout: .now() + limit) == .success else { return false }
        return outcome.status == errSecSuccess
    }

    /// cx-4av5t: on some fleet hosts the probe's SecItemAdd never returned (a locked login
    /// keychain waits in securityd), and the suite hung 300 s before any test ran. A probe
    /// write that never answers counts as no writable keychain.
    @Test(.timeLimit(.minutes(1)))
    func aKeychainThatNeverAnswersCountsAsNotWritable() {
        let never = DispatchSemaphore(value: 0)
        #expect(!Self.writable { never.wait(); return errSecSuccess })
    }

    @Test
    func tokenItemsUseDeviceOnlyProtection() {
        #expect(
            KeychainStackTokenStore.keychainAccessibility
                == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
    }

    /// air-blue, NIGHTLY 87d1cac, idle: every token read also ran an accessibility
    /// SecItemUpdate (about 26 reads a second). A read of bytes already stored
    /// device-only skips it; bytes another process wrote still get it once.
    @Test
    func aReadOfAlreadyHardenedBytesSkipsTheAccessibilityUpdate() {
        let token = Data("token-a".utf8)
        #expect(KeychainStackTokenStore.readNeedsAccessibilityUpdate(token, hardened: nil))
        #expect(!KeychainStackTokenStore.readNeedsAccessibilityUpdate(token, hardened: token))
        #expect(KeychainStackTokenStore.readNeedsAccessibilityUpdate(Data("token-b".utf8), hardened: token))
    }

    @Test(.enabled(if: keychainWritable, "no keychain that reads back what it writes (no GUI login session, or a default keychain outside the search list)"))
    func repeatedTokenReadsWriteTheKeychainOnlyOncePerToken() async throws {
        let service = "cmux-test-read-no-write-\(UUID().uuidString)"
        let writer = KeychainStackTokenStore(service: service)
        #expect(await writer.trySetTokens(accessToken: "access-1", refreshToken: "refresh-1"))

        // A second store of the same bundle (the CLI, a relaunch) has no cache: it reads the Keychain.
        let reader = KeychainStackTokenStore(service: service)
        for _ in 0..<5 {
            #expect(await reader.getStoredAccessToken() == "access-1")
            #expect(await reader.getStoredRefreshToken() == "refresh-1")
        }
        #expect(await reader.readAccessibilityUpdateCount() == 2)

        // New bytes from another store: the reader updates that item once more.
        _ = await writer.trySetTokens(accessToken: "access-2", refreshToken: "refresh-1")
        #expect(await reader.getStoredAccessToken() == "access-2")
        #expect(await reader.getStoredAccessToken() == "access-2")
        #expect(await reader.readAccessibilityUpdateCount() == 3)
        await writer.clearTokens()
    }

    @Test(.enabled(if: keychainWritable, "no keychain that reads back what it writes (no GUI login session, or a default keychain outside the search list)"))
    func clearingLegacyTokensPreservesSameAccountInAnotherService() async throws {
        let projectID = UUID().uuidString
        let account = "stack-auth-access-\(projectID)"
        let unrelatedService = "cmux-test-unrelated-\(UUID().uuidString)"
        let unrelatedToken = Data("unrelated-token".utf8)
        let unrelatedQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: unrelatedService,
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(unrelatedQuery as CFDictionary)
        defer { _ = SecItemDelete(unrelatedQuery as CFDictionary) }

        var insertion = unrelatedQuery
        insertion[kSecValueData as String] = unrelatedToken
        insertion[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlock
        try #require(SecItemAdd(insertion as CFDictionary, nil) == errSecSuccess)

        let store = KeychainStackTokenStore(
            service: "cmux-test-current-\(UUID().uuidString)",
            legacyProjectID: projectID
        )
        await store.clearTokens()

        var lookup = unrelatedQuery
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        #expect(
            SecItemCopyMatching(lookup as CFDictionary, &result)
                == errSecSuccess
        )
        #expect(result as? Data == unrelatedToken)
    }
    #endif
}
