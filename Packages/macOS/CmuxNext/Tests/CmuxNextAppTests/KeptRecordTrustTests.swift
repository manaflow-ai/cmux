import CryptoKit
import Darwin
import Foundation
@testable import CmuxNextUpdater
import Testing

/// What a kept build's record may vouch for (cmux#41013 review follow-ups). The record is a file
/// beside the bundle, so a process that changes the bundle can take its seal again and write a new
/// record: only a record signed with the app's Keychain key (``KeptRecordKey``) spares the full
/// check. The seal is taken again right before the swap moves the bundle into place. A build whose
/// check or first run fails is not tried again at every launch, only once another build runs.
@Suite(.serialized) struct KeptRecordTrustTests {
    private nonisolated static let key = SymmetricKey(size: .bits256)

    private nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private static func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "KeptRecordTrustTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func makeBundle(at url: URL, build: String) throws {
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleVersion": build, "CFBundleShortVersionString": "1.0.0-nightly.\(build)"]
        try info.write(to: contents.appending(path: "Info.plist"))
        try Data("ok()".utf8).write(to: contents.appending(path: "Resources/app.js"))
    }

    private static func store(_ root: URL, full: Counter, team: String? = "TEAM", key: SymmetricKey? = Self.key) -> KeptVersionStore {
        KeptVersionStore(root: root.appending(path: "versions"), teamID: { _ in full.add(); return team },
                         quickTeamID: { _ in team }, recordKey: { key })
    }

    private static func mac(_ message: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: Self.key).map { String(format: "%02x", $0) }.joined()
    }

    /// Rewrites the record of build 100 (schemas chats=3) as an older updater signed it: the same
    /// digest with no version, signed in the original record format.
    @discardableResult
    private static func writeLegacyRecord(beside bundle: URL) throws -> KeptRecord {
        let file = bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var legacy = try #require(KeptRecord.read(from: file))
        var seal = try #require(legacy.seal)
        seal.version = nil
        legacy.seal = seal
        legacy.mac = mac("cmux kept build v2\u{0}100\u{0}TEAM\u{0}\(seal.digest)\u{0}\(seal.items)\u{0}chats=3")
        try legacy.save(to: file)
        return legacy
    }

    @Test func aRecordWrittenForAChangedBundleIsNotTrusted() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let app = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "100")
        try store.keep(bundle: app, build: "100", limit: 2)
        let kept = try #require(store.list(teams: false).first)
        _ = store.checkedTeam(of: kept)
        #expect(full.value == 1, "a signed record spares the full check")

        // Change a script, then write the record the change would need: its seal taken again.
        try Data("evil()".utf8).write(to: kept.bundle.appending(path: "Contents/Resources/app.js"))
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var forged = try #require(KeptRecord.read(from: file))
        forged.seal = KeptSeal(bundle: kept.bundle)
        try forged.save(to: file)
        _ = store.checkedTeam(of: kept)
        #expect(full.value == 2, "a record whose MAC does not cover its seal is checked in full")

        // No Keychain key (an ad hoc build): no record is trusted.
        let keyless = Self.store(root, full: full, key: nil)
        _ = keyless.checkedTeam(of: kept)
        #expect(full.value == 3)
    }

    /// The store schemas a record names let a rollback skip the kept build's own CLI, so they are
    /// signed with the rest: a record edited to say an old build reads newer stores (cmux#41013
    /// review) is not believed, and the rollback asks the build itself.
    @Test func editedStoreSchemasAreNotBelieved() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Self.store(root, full: Counter())
        let app = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "100")
        try store.keep(bundle: app, build: "100", limit: 2, record: KeptRecord(build: "100", storeSchemas: ["chats": 3]))
        let kept = try #require(store.list(teams: false).first)
        #expect(kept.storeSchemas == ["chats": 3], "the schemas this app wrote count")

        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var forged = try #require(KeptRecord.read(from: file))
        forged.storeSchemas = ["chats": 9]
        try forged.save(to: file)
        let listed = try #require(store.list(teams: false).first)
        #expect(listed.storeSchemas == nil, "edited schemas are not believed")
        let decided = RollbackDecision.decide(kept: [listed], build: "100", running: "200", stored: ["chats": 9], teamID: "TEAM")
        #expect(decided == .failure(.predatesRollback(listed)), "an old build is not let at newer stores on the record's word")

        // A record with no key behind it (an ad hoc build) vouches for no schemas either.
        try forged.save(to: file)
        #expect(Self.store(root, full: Counter(), key: nil).list(teams: false).first?.storeSchemas == nil)
    }

    /// A rollback whose quit was refused puts the running build back (RollbackSwap.undo). The kept build sat
    /// in the app's place meanwhile, so undo checks every file again before it seals and signs it; one
    /// changed then keeps no record, and a later Go back checks it in full (cmux#41013 review).
    @Test func undoChecksTheKeptBuildAgainBeforeSealingIt() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = KeptVersionStore(root: root.appending(path: "versions"), teamID: { bundle in
            full.add()
            let script = try? String(contentsOf: bundle.appending(path: "Contents/Resources/app.js"), encoding: .utf8)
            return script == "ok()" ? "TEAM" : nil
        }, quickTeamID: { _ in "TEAM" }, recordKey: { Self.key })
        let app = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "200")
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let target = store.checkedVersion(try #require(store.list(teams: false).first))
        let file = target.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        let record = KeptRecord.read(from: file)

        // Unchanged while it ran: sealed and signed again, so going back again needs no full check.
        try RollbackSwap.perform(current: app, currentBuild: "200", target: target, store: store, limit: 2)
        try RollbackSwap.undo(current: app, runningBuild: "200", target: target, targetRecord: record, store: store)
        let checks = full.value
        let again = store.checkedVersion(try #require(store.list(teams: false).first { $0.build == "100" }))
        #expect(again.teamID == "TEAM")
        #expect(store.stillSealed(again))
        #expect(full.value == checks, "a clean undo leaves a trusted seal")

        // Changed while it ran: no record, so the next Go back checks every file and refuses it.
        let record2 = KeptRecord.read(from: file)
        try RollbackSwap.perform(current: app, currentBuild: "200", target: again, store: store, limit: 2)
        try Data("evil()".utf8).write(to: app.appending(path: "Contents/Resources/app.js"))
        try RollbackSwap.undo(current: app, runningBuild: "200", target: again, targetRecord: record2, store: store)
        #expect(KeptRecord.read(from: file) == nil, "a bundle that fails the check keeps no record")
        let changed = try #require(store.list(teams: false).first { $0.build == "100" })
        #expect(store.checkedTeam(of: changed) == nil)
    }

    @Test func theSwapRefusesABundleChangedAfterTheCheck() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Self.store(root, full: Counter())
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let target = store.checkedVersion(try #require(store.list(teams: false).first))
        #expect(target.teamID == "TEAM")
        try Data("evil()".utf8).write(to: target.bundle.appending(path: "Contents/Resources/app.js"))
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")

        #expect(throws: RollbackSwap.Changed.self) {
            try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
        }
        #expect(FileManager.default.fileExists(atPath: target.bundle.path), "nothing moved")
        #expect(NSDictionary(contentsOf: current.appending(path: "Contents/Info.plist"))?["CFBundleVersion"] as? String == "200")
    }

    @Test(arguments: ["", "Contents/Resources"])
    func directoryXattrsLeaveTheSealAndAllowTheSwap(path: String) throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let target = try #require(store.list().first)
        let before = try #require(KeptSeal(bundle: target.bundle))
        let folder = path.isEmpty ? target.bundle : target.bundle.appending(path: path)

        try #require(Darwin.setxattr(folder.path, "org.cmux.kept-seal-test", "value", 5, 0, 0) == 0)

        #expect(KeptSeal(bundle: target.bundle) == before)
        #expect(store.checkedTeam(of: target) == "TEAM")
        #expect(full.value == 1, "the original full check still counts")
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")
        try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
        #expect(NSDictionary(contentsOf: current.appending(path: "Contents/Info.plist"))?["CFBundleVersion"] as? String == "100")
    }

    enum BundleChange: CaseIterable, Sendable {
        case writeFile, addFile, removeFile, renameFile, chmodFile, replaceFile, chmodFolder, replaceFolder, retargetSymlink
    }

    @Test(arguments: BundleChange.allCases)
    func changesInsideTheBundleBreakItsSeal(change: BundleChange) throws {
        let root = try Self.scratch()
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "100")
        let resources = app.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        let file = resources.appending(path: "app.js")
        let other = resources.appending(path: "alt.js")
        let link = resources.appending(path: "link.js")
        let empty = resources.appending(path: "empty", directoryHint: .isDirectory)
        try Data("ok()".utf8).write(to: other)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "app.js")
        try files.createDirectory(at: empty, withIntermediateDirectories: false)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resources.path)
        let before = try #require(KeptSeal(bundle: app))

        switch change {
        case .writeFile:
            // Keep the file's size and inode so the seal has to notice ctime.
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.write(contentsOf: Data("no()".utf8))
        case .addFile:
            try Data().write(to: resources.appending(path: "new.js"))
        case .removeFile:
            try files.removeItem(at: other)
        case .renameFile:
            try files.moveItem(at: other, to: resources.appending(path: "new.js"))
        case .chmodFile:
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        case .replaceFile:
            let replacement = root.appending(path: "replacement.js")
            try Data("ok()".utf8).write(to: replacement)
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: replacement.path)
            try #require(Darwin.rename(replacement.path, file.path) == 0)
        case .chmodFolder:
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resources.path)
        case .replaceFolder:
            let replacement = root.appending(path: "replacement", directoryHint: .isDirectory)
            try files.createDirectory(at: replacement, withIntermediateDirectories: false)
            try files.removeItem(at: empty)
            try files.moveItem(at: replacement, to: empty)
        case .retargetSymlink:
            try files.removeItem(at: link)
            try files.createSymbolicLink(atPath: link.path, withDestinationPath: "alt.js")
        }

        let after = try #require(KeptSeal(bundle: app))
        #expect(after != before)
    }

    @Test(arguments: [false, true])
    func anOldRecordUsesTheSealFromItsNewCheck(changedAfterCheck: Bool) throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2, record: KeptRecord(build: "100", storeSchemas: ["chats": 3]))
        let kept = try #require(store.list(teams: false).first)
        try Self.writeLegacyRecord(beside: kept.bundle)

        let listed = try #require(store.list(teams: false).first)
        #expect(listed.storeSchemas == ["chats": 3])
        let target = store.checkedVersion(listed)
        #expect(target.teamID == "TEAM")
        #expect(full.value == 2, "an old seal needs a full check")
        _ = store.list()
        #expect(full.value == 2, "the passing check wrote the new seal into the record")
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")
        // The swap compares the seal the click carried, not the record, which can change after it.
        let file = target.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        try Data("{}".utf8).write(to: file)

        if changedAfterCheck {
            try Data("changed".utf8).write(to: target.bundle.appending(path: "Contents/Resources/app.js"))
            #expect(throws: RollbackSwap.Changed.self) {
                try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
            }
        } else {
            try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
            #expect(NSDictionary(contentsOf: current.appending(path: "Contents/Info.plist"))?["CFBundleVersion"] as? String == "100")
        }
    }

    /// A build from before the version field saves the record without it (its first run sets
    /// `warmed`). The MAC binds the version, so that record is not trusted. A passing full check signs
    /// it again without its schemas, so the next list is quick again.
    @Test(arguments: [false, true])
    func aRecordSavedWithoutItsVersionIsSignedAgainWithoutSchemas(otherBuild: Bool) throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let app = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "100")
        try store.keep(bundle: app, build: "100", limit: 2, record: KeptRecord(build: "100", storeSchemas: ["chats": 3]))
        let kept = try #require(store.list(teams: false).first)
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var stripped = try #require(KeptRecord.read(from: file))
        #expect(stripped.isAuthentic(key: Self.key))

        stripped.seal?.version = nil
        stripped.warmed = true
        try stripped.save(to: file)
        #expect(!stripped.isAuthentic(key: Self.key))
        #expect(store.list(teams: false).first?.storeSchemas == nil, "schemas in an untrusted record never count")
        if otherBuild { try Self.makeBundle(at: kept.bundle, build: "101") }

        let target = store.checkedVersion(try #require(store.list(teams: false).first))
        #expect(target.teamID == "TEAM")
        #expect(target.checkedSeal == KeptSeal(bundle: kept.bundle))
        #expect(full.value == 2, "an untrusted record gets a full check")
        let written = try #require(KeptRecord.read(from: file))
        if otherBuild {
            #expect(written == stripped, "a record for another build is left as it was")
            return
        }
        #expect(written.storeSchemas == nil, "unsigned schemas are never signed")
        #expect(written.warmed == true)
        #expect(written.seal?.version == KeptSeal.currentVersion)
        #expect(written.isAuthentic(key: Self.key))
        #expect(store.list().first?.teamID == "TEAM")
        #expect(full.value == 2, "the record signed again spares the full check")
    }

    enum SealMismatch: CaseIterable, Sendable {
        case fileXattr, newerSealVersion
    }

    /// macOS can write an xattr to a file in a kept build, which moves the file's ctime. A newer
    /// build can write a seal version this build does not take. Both get a full check at the click.
    @Test(arguments: SealMismatch.allCases)
    func aSealThatNoLongerMatchesStillAllowsTheSwap(mismatch: SealMismatch) throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let listed = try #require(store.list(teams: false).first)
        let file = listed.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var record = try #require(KeptRecord.read(from: file))
        let sealed = try #require(record.seal)

        switch mismatch {
        case .fileXattr:
            let script = listed.bundle.appending(path: "Contents/Resources/app.js")
            try #require(Darwin.setxattr(script.path, "org.cmux.kept-seal-test", "value", 5, 0, 0) == 0)
            try #require(KeptSeal(bundle: listed.bundle) != sealed, "the xattr moved the file's ctime")
        case .newerSealVersion:
            record.seal?.version = KeptSeal.currentVersion + 1
            record.sign(key: Self.key)
            try record.save(to: file)
            try #require(record.isAuthentic(key: Self.key))
        }

        let target = store.checkedVersion(listed)
        #expect(target.teamID == "TEAM")
        #expect(target.checkedSeal == KeptSeal(bundle: listed.bundle))
        #expect(full.value == 2, "a seal that does not match needs a full check")

        // The passing check upgrades the record, so the next list takes the quick check.
        let upgraded = try #require(KeptRecord.read(from: file))
        #expect(upgraded.seal?.version == KeptSeal.currentVersion)
        #expect(upgraded.seal == KeptSeal(bundle: listed.bundle))
        #expect(upgraded.isAuthentic(key: Self.key))
        #expect(store.list().first?.teamID == "TEAM")
        #expect(full.value == 2, "the upgraded record spares the full check")

        // The swap compares the seal the click carried, not the record, which can change after it.
        try FileManager.default.removeItem(at: file)
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")
        try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
        #expect(NSDictionary(contentsOf: current.appending(path: "Contents/Info.plist"))?["CFBundleVersion"] as? String == "100")
    }

    @Test func theFullCheckFallbackRefusesAnotherBuild() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let kept = try #require(store.list(teams: false).first)
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        let record = try #require(KeptRecord.read(from: file))

        // Another signed build in its place: the record's schemas belong to build 100, not to it.
        try Self.makeBundle(at: kept.bundle, build: "101")
        let listed = try #require(store.list(teams: false).first)
        let target = store.checkedVersion(listed)
        #expect(target.teamID == nil)
        #expect(target.checkedSeal == nil)
        #expect(full.value == 1, "the build guard refuses before the signature check")
        #expect(KeptRecord.read(from: file) == record, "a refused build leaves the record as it was")
    }

    @Test(arguments: [nil, "OTHER"] as [String?])
    func theFullCheckFallbackRefusesAFailedCheckOrAnotherTeam(team: String?) throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try Self.store(root, full: Counter()).keep(bundle: old, build: "100", limit: 2)
        let full = Counter()
        let store = Self.store(root, full: full, team: team)
        let kept = try #require(store.list(teams: false).first)
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        let record = try #require(KeptRecord.read(from: file))
        let script = kept.bundle.appending(path: "Contents/Resources/app.js")
        try #require(Darwin.setxattr(script.path, "org.cmux.kept-seal-test", "value", 5, 0, 0) == 0)

        let target = store.checkedVersion(kept)
        #expect(target.teamID == nil)
        #expect(target.checkedSeal == nil)
        #expect(full.value == 1)
        #expect(KeptRecord.read(from: file) == record, "a failed check never upgrades the record")
    }

    /// A target that skipped the click's check carries no seal: a record never lets it swap.
    @Test func theSwapRefusesAnOldRecordWithNoCarriedSeal() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Self.store(root, full: Counter())
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2, record: KeptRecord(build: "100", storeSchemas: ["chats": 3]))
        let kept = try #require(store.list(teams: false).first)
        try Self.writeLegacyRecord(beside: kept.bundle)
        let target = try #require(store.list(teams: false).first)
        #expect(target.checkedSeal == nil)

        #expect(!store.stillSealed(target))
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")
        #expect(throws: RollbackSwap.Changed.self) {
            try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
        }
        #expect(FileManager.default.fileExists(atPath: target.bundle.path), "nothing moved")
    }

    /// The quick check reads only the executable and its Info.plist. A process that changes a
    /// resource and deletes the record after the click must not get the change swapped in.
    @Test func aRecordDeletedAfterTheQuickCheckDoesNotLetAChangeSwap() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full)
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let target = store.checkedVersion(try #require(store.list(teams: false).first))
        let file = target.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        #expect(target.teamID == "TEAM")
        #expect(full.value == 1, "the quick path")
        #expect(target.checkedSeal == KeptRecord.read(from: file)?.seal)

        try FileManager.default.removeItem(at: file)
        try Data("evil()".utf8).write(to: target.bundle.appending(path: "Contents/Resources/app.js"))
        #expect(!store.stillSealed(target))
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")
        #expect(throws: RollbackSwap.Changed.self) {
            try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
        }
        #expect(FileManager.default.fileExists(atPath: target.bundle.path), "nothing moved")
    }

    /// With no trusted record the click checks every file. The schema probe can take 30 s after
    /// that, so the swap compares the seal of that check.
    @Test(arguments: [false, true])
    func theFullCheckWithNoTrustedRecordCarriesItsSeal(changedAfterCheck: Bool) throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full, key: nil)
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2)
        let target = store.checkedVersion(try #require(store.list(teams: false).first))
        #expect(target.teamID == "TEAM")
        #expect(full.value == 2, "no key: the click checks every file")
        #expect(target.checkedSeal != nil)
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")

        if changedAfterCheck {
            try Data("evil()".utf8).write(to: target.bundle.appending(path: "Contents/Resources/app.js"))
            #expect(throws: RollbackSwap.Changed.self) {
                try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
            }
        } else {
            try RollbackSwap.perform(current: current, currentBuild: "200", target: target, store: store, limit: 2)
            #expect(NSDictionary(contentsOf: current.appending(path: "Contents/Info.plist"))?["CFBundleVersion"] as? String == "100")
        }
    }

    @Test func undoWritesAnOldRecordAgainInTheNewFormat() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Self.store(root, full: Counter())
        let app = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "200")
        let old = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: old, build: "100")
        try store.keep(bundle: old, build: "100", limit: 2, record: KeptRecord(build: "100", storeSchemas: ["chats": 3]))
        let kept = try #require(store.list(teams: false).first)
        let legacy = try Self.writeLegacyRecord(beside: kept.bundle)
        let target = store.checkedVersion(kept)
        #expect(target.teamID == "TEAM")

        try RollbackSwap.perform(current: app, currentBuild: "200", target: target, store: store, limit: 2)
        try RollbackSwap.undo(current: app, runningBuild: "200", target: target, targetRecord: legacy, store: store)
        let file = target.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        let written = try #require(KeptRecord.read(from: file))
        let seal = try #require(written.seal)
        #expect(seal.version == KeptSeal.currentVersion)
        #expect(seal == KeptSeal(bundle: target.bundle))
        #expect(written.mac == Self.mac("cmux kept build v3\u{0}\(KeptSeal.currentVersion)\u{0}100\u{0}TEAM\u{0}\(seal.digest)\u{0}\(seal.items)\u{0}chats=3"))
    }

    @Test func aBuildThatFailsItsCheckIsTriedAgainOnlyWhenAnotherBuildRuns() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let full = Counter()
        let store = Self.store(root, full: full, team: nil)
        let app = root.appending(path: "a/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: app, build: "100")
        try store.keep(bundle: app, build: "100", limit: 2, check: .later)

        #expect(store.sealPending(runningBuild: "200").isEmpty)
        #expect(store.sealPending(runningBuild: "200").isEmpty)
        #expect(full.value == 1, "not again at the next launch of the same build")
        #expect(store.sealPending(runningBuild: "201").isEmpty)
        #expect(full.value == 2, "a new build tries once")
    }
}
