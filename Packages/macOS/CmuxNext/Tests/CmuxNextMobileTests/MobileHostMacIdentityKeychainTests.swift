import CmuxNextCompat
import Foundation
import LocalAuthentication
import Security
import Testing
@testable import CmuxNextMobile

/// The guard of the Keychain UI switch these tests share, as the app shares its one (`AppServices`):
/// the switch is the process's, so two instances overlapping in parallel tests would restore it early.
nonisolated let testLoginKeychain = LoginKeychain()

/// The Mac's identity key in the Keychain never shows UI. Leo, 2026-10-31, on a rebuilt DEV app:
/// "cmux DEV cloud-firstsend wants to use your confidential information stored in 'cmux iPhone host
/// identity' in your keychain."
@Suite struct MobileHostMacIdentityKeychainTests {
    /// What each Keychain call saw: its query and whether Keychain UI was on during it.
    // crash-allow: every stored var is private and read or written only inside `lock.withLock`; `lock` is an immutable let.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedQueries: [[String: Any]] = []
        private var recordedInteraction: [Bool] = []
        private var stored: Data?
        private var copyStatus: OSStatus?

        /// `copyStatus`, when set, is what every read returns (an item the read is refused).
        init(copyStatus: OSStatus? = nil) { self.copyStatus = copyStatus }

        /// From now on every read returns `status` (nil: the reads answer again).
        func refuseReads(_ status: OSStatus?) { lock.withLock { copyStatus = status } }

        /// The item is removed (a reset Keychain): reads find nothing until a key is added again.
        func forgetItem() { lock.withLock { stored = nil } }
        var storedKey: Data? { lock.withLock { stored } }

        var queries: [[String: Any]] { lock.withLock { recordedQueries } }
        var interactionDuringCalls: [Bool] { lock.withLock { recordedInteraction } }

        func record(_ query: [String: Any]) {
            lock.withLock {
                recordedQueries.append(query)
                recordedInteraction.append(LoginKeychain.userInteractionAllowed)
            }
        }

        var calls: MobileHostSecItems {
            MobileHostSecItems(
                copy: { [self] query in
                    record(query)
                    return lock.withLock {
                        if let copyStatus { return (copyStatus, nil) }
                        return (stored == nil ? errSecItemNotFound : errSecSuccess, stored)
                    }
                },
                update: { [self] query, _ in record(query); return errSecUnimplemented },
                add: { [self] query in
                    record(query)
                    return lock.withLock {
                        if stored != nil || copyStatus != nil { return errSecDuplicateItem }
                        stored = query[kSecValueData as String] as? Data
                        return errSecSuccess
                    }
                },
                delete: { [self] query in record(query); return errSecUnimplemented })
        }
    }

    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MobileHostMacIdentityKeychainTests-\(UUID().uuidString)")
    }

    @Test func theItemIsThisBundleIDsAlone() {
        let dev = MobileHostMacIdentityStore(bundleID: "com.cmuxterm.app.debug.cloud.firstsend", stateDirectory: scratch(), loginKeychain: testLoginKeychain)
        let nightly = MobileHostMacIdentityStore(bundleID: "com.cmuxterm.app.nightly", stateDirectory: scratch(), loginKeychain: testLoginKeychain)
        #expect(dev.service == "com.cmuxterm.app.debug.cloud.firstsend.iphone-host.identity")
        #expect(nightly.service == "com.cmuxterm.app.nightly.iphone-host.identity")
        let query = MobileHostMacIdentityStore.readQuery(service: dev.service)
        #expect(query[kSecAttrService as String] as? String == dev.service)
        #expect(query[kSecAttrAccount as String] as? String == "identity")
    }

    @Test func theReadAndAddAskForNoUI() throws {
        for query in [MobileHostMacIdentityStore.readQuery(service: "s"),
                      MobileHostMacIdentityStore.addQuery(service: "s", privateKey: Data([1]))] {
            let context = try #require(query[kSecUseAuthenticationContext as String] as? LAContext)
            #expect(context.interactionNotAllowed)
        }
    }

    @Test func everyKeychainCallRunsWithKeychainUIOff() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let first = try store.loadOrCreate()
        #expect(try store.loadOrCreate() == first)
        // read (not found), add, read (found)
        #expect(recorder.queries.count == 3)
        #expect(recorder.interactionDuringCalls.allSatisfy { !$0 })
        #expect(recorder.queries.allSatisfy { $0[kSecAttrService as String] as? String == "test.bundle.iphone-host.identity" })
        #expect(!FileManager.default.fileExists(atPath: store.fallbackFile.path))
    }

    /// An item an earlier build signed another way made: the read is refused (no prompt), and the
    /// store keeps a key of its own in the file, the same one every launch.
    @Test func aRefusedItemFallsBackToTheFileWithoutAsking() throws {
        let recorder = Recorder(copyStatus: errSecInteractionNotAllowed)
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let first = try store.loadOrCreate()
        #expect(FileManager.default.fileExists(atPath: store.fallbackFile.path))
        #expect(try store.loadOrCreate() == first)
        #expect(recorder.interactionDuringCalls.allSatisfy { !$0 })
    }

    /// The Keychain refused one read at launch (2026-11-02, -25293) and the store made a file key, a
    /// second identity beside the Keychain's. Later launches proved whichever store answered, so the
    /// phone that pinned the Keychain key refused this Mac (`mac_identity_changed`) whenever the
    /// Keychain refused again, until a relaunch (2026-11-03). A refused read must never prove another
    /// key than the Keychain's: it waits (throws) instead of minting one.
    @Test func aKeychainThatRefusesSometimesKeepsOneIdentity() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let pinned = try store.loadOrCreate(fileStoreOnRefusal: false)
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecMissingEntitlement] {
            recorder.refuseReads(status)
            #expect(throws: MobileHostMacIdentityError.keychainRefused(status)) { try store.loadOrCreate(fileStoreOnRefusal: false) }
            #expect(!FileManager.default.fileExists(atPath: store.fallbackFile.path))
            recorder.refuseReads(nil)
            #expect(try store.loadOrCreate(fileStoreOnRefusal: false) == pinned)
        }
    }

    /// A Mac already split (this nightly since 2026-11-02: a file key beside the Keychain's) heals at the
    /// next read that answers: the file key stops counting, so no later refused read proves it, and is
    /// set aside (never deleted: a phone may have pinned it while the Mac was split).
    @Test func aSecondIdentityInTheFileIsSetAsideWhenTheKeychainAnswers() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let pinned = try store.loadOrCreate()
        let second = MobileHostMacIdentity.generate()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try second.privateKey.write(to: store.fallbackFile)
        #expect(try store.loadOrCreate() == pinned)
        #expect(!FileManager.default.fileExists(atPath: store.fallbackFile.path))
        let aside = try Data(contentsOf: store.fallbackFile.appendingPathExtension("superseded"))
        #expect(MobileHostMacIdentity.restore(aside) == second)
        recorder.refuseReads(errSecAuthFailed)
        #expect(throws: MobileHostMacIdentityError.keychainRefused(errSecAuthFailed)) { try store.loadOrCreate(fileStoreOnRefusal: false) }
    }

    /// A Mac still split when the fixed build first runs, with the Keychain refusing: the old code (and
    /// the first fix) proved the file key, so the phone that pinned the Keychain's saw
    /// `mac_identity_changed` until the Keychain answered and a relaunch. A refused read proves no file
    /// key: it waits for the Keychain's. Only the DEV fallback after its retries uses the file.
    @Test func aRefusedReadNeverProvesTheFileKeyBesideTheKeychainItem() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let pinned = try store.loadOrCreate()
        let second = MobileHostMacIdentity.generate()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try second.privateKey.write(to: store.fallbackFile)
        recorder.refuseReads(errSecInteractionNotAllowed)
        #expect(throws: MobileHostMacIdentityError.keychainRefused(errSecInteractionNotAllowed)) {
            try store.loadOrCreate(fileStoreOnRefusal: false)
        }
        #expect(try store.loadOrCreate(fileStoreOnRefusal: true) == second)
        recorder.refuseReads(nil)
        #expect(try store.loadOrCreate(fileStoreOnRefusal: false) == pinned)
        #expect(!FileManager.default.fileExists(atPath: store.fallbackFile.path))
    }
    /// A DEV tag republished (drawn-tabs, 2026-11-25): the first build made the Keychain item and the
    /// phone pinned it; the rebuild is signed another way and every read is refused. It used to mint a
    /// file key after a minute of retries, a new identity the phone refused as `mac_identity_changed`.
    /// The DEV store keeps a copy of the Keychain key and proves it at once.
    @Test func aRebuiltDevTagProvesTheSameKeyWhenTheKeychainRefuses() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = MobileHostMacIdentityStore(bundleID: "com.cmuxterm.app.debug.drawn.tabs", stateDirectory: directory,
                                               keepsKeychainCopy: true, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let pinned = try first.loadOrCreate(fileStoreOnRefusal: false)
        let copy = try #require(first.keychainCopyFile)
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        recorder.refuseReads(errSecInteractionNotAllowed)
        let rebuilt = MobileHostMacIdentityStore(bundleID: "com.cmuxterm.app.debug.drawn.tabs", stateDirectory: directory,
                                                 keepsKeychainCopy: true, keychain: recorder.calls, loginKeychain: testLoginKeychain)
        #expect(try rebuilt.loadOrCreate(fileStoreOnRefusal: false) == pinned)
        #expect(try rebuilt.loadOrCreate(fileStoreOnRefusal: true) == pinned)
        #expect(!FileManager.default.fileExists(atPath: rebuilt.fallbackFile.path))
        #expect(recorder.interactionDuringCalls.allSatisfy { !$0 })
    }

    /// A DEV build that already read its Keychain key (an install from before the copy existed) writes
    /// the copy then, so its next rebuild keeps the identity too; a stale copy is replaced.
    @Test func aDevBuildCopiesTheKeyItReadsAndReplacesAStaleCopy() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pinned = try MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keychain: recorder.calls,
                                                    loginKeychain: testLoginKeychain).loadOrCreate()
        let dev = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keepsKeychainCopy: true,
                                             keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let copy = try #require(dev.keychainCopyFile)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        // The Keychain answered, so nothing made the state folder yet: make it for the stale copy.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try MobileHostMacIdentity.generate().privateKey.write(to: copy)
        #expect(try dev.loadOrCreate() == pinned)
        #expect(MobileHostMacIdentity.restore(try Data(contentsOf: copy)) == pinned)
    }

    /// The DEV build's Keychain item is gone (2026-11-24, paged-horizontal-tabs): the copy is proved and
    /// stored in the Keychain again; no new key, so the phone that pinned it still connects.
    @Test func aDevBuildWhoseKeychainItemIsGoneProvesItsCopy() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "test.bundle", stateDirectory: directory, keepsKeychainCopy: true,
                                               keychain: recorder.calls, loginKeychain: testLoginKeychain)
        let pinned = try store.loadOrCreate(fileStoreOnRefusal: false)
        recorder.forgetItem()
        #expect(try store.loadOrCreate(fileStoreOnRefusal: false) == pinned)
        #expect(recorder.storedKey == pinned.privateKey)
        #expect(!FileManager.default.fileExists(atPath: store.fallbackFile.path))
    }

    /// Release builds (nightly, stable) keep no copy on disk: the key stays in the Keychain alone.
    @Test func aReleaseStoreKeepsNoCopy() throws {
        let recorder = Recorder()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MobileHostMacIdentityStore(bundleID: "com.cmuxterm.app.nightly", stateDirectory: directory, keychain: recorder.calls,
                                               loginKeychain: testLoginKeychain)
        _ = try store.loadOrCreate(fileStoreOnRefusal: false)
        #expect(store.keychainCopyFile == nil)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isEmpty)
    }
}
