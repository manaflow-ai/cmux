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
        let target = try #require(store.list(teams: false).first)
        let file = target.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        let record = KeptRecord.read(from: file)

        // Unchanged while it ran: sealed and signed again, so going back again needs no full check.
        try RollbackSwap.perform(current: app, currentBuild: "200", target: target, store: store, limit: 2)
        try RollbackSwap.undo(current: app, runningBuild: "200", target: target, targetRecord: record, store: store)
        let again = try #require(store.list(teams: false).first { $0.build == "100" })
        #expect(store.stillSealed(again))
        let checks = full.value
        #expect(store.checkedTeam(of: again) == "TEAM")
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
        let target = try #require(store.list(teams: false).first)
        #expect(store.checkedTeam(of: target) == "TEAM")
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
        let file = kept.bundle.deletingLastPathComponent().appending(path: KeptVersionStore.recordName)
        var legacy = try #require(KeptRecord.read(from: file))
        var seal = try #require(legacy.seal)
        seal.version = nil
        seal.digest = String(repeating: "0", count: 64)
        legacy.seal = seal
        // Sign the fixture with the original record format so it exercises a real upgrade.
        let message = Data("cmux kept build v2\u{0}100\u{0}TEAM\u{0}\(seal.digest)\u{0}\(seal.items)\u{0}chats=3".utf8)
        legacy.mac = HMAC<SHA256>.authenticationCode(for: message, using: Self.key).map { String(format: "%02x", $0) }.joined()
        try legacy.save(to: file)

        let listed = try #require(store.list(teams: false).first)
        #expect(listed.storeSchemas == ["chats": 3])
        let target = store.checkedVersion(listed)
        #expect(target.teamID == "TEAM")
        #expect(full.value == 2, "an old seal needs a full check")
        let current = root.appending(path: "Applications/cmux.app", directoryHint: .isDirectory)
        try Self.makeBundle(at: current, build: "200")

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
