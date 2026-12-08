import CmuxNextCompat
public import CryptoKit
public import Foundation
import Darwin

/// Previous app versions kept for rollback (`updates.keepPreviousVersions`):
/// `<root>/<build>/<App>.app`, cloned (APFS clonefile, no extra disk until
/// blocks change) right before Sparkle installs over the running bundle.
///
/// Each kept build has a record beside it (`<root>/<build>/kept.json`, ``KeptRecord``): when it was
/// kept, its build date, the store schemas it reads, and the signing team a full check of every file
/// found, sealed (``KeptSeal``). A rollback trusts that team while the seal matches instead of checking
/// the whole bundle again (a deep check of a CEF bundle took seconds, and a rollback made three: the
/// list, the running app, the prune). The full check runs off the click and off the quit: right after
/// the staging keep's clone (``sealPending()``, which a quit does not wait for), or for a keep made at a
/// click (the swap, an install) or cut short by a quit, at the next launch.
nonisolated public struct KeptVersionStore: Sendable {
    public let root: URL
    /// The signing team of a bundle with a full check of every file (SecStaticCode in the app;
    /// injected in tests). Used when keeping a build or when its stored seal cannot be used.
    public let teamID: @Sendable (URL) -> String?
    /// The signing team of a bundle with the quick check a rollback makes at the click: the main
    /// executable and its Info.plist. Its resources are covered by the seal of the full check.
    public let quickTeamID: @Sendable (URL) -> String?
    /// The key that authenticates each record's sealed team (``KeptRecordKey``, a Keychain item only
    /// this app's signature reads); nil: no record is trusted, and every rollback checks every file.
    public let recordKey: @Sendable () -> SymmetricKey?
    /// The clock a keep records (tests set one).
    public var now: @Sendable () -> Date = { Date() }

    public init(root: URL, teamID: @escaping @Sendable (URL) -> String?, quickTeamID: (@Sendable (URL) -> String?)? = nil,
                recordKey: @escaping @Sendable () -> SymmetricKey? = { nil }) {
        self.root = root
        self.teamID = teamID
        self.quickTeamID = quickTeamID ?? teamID
        self.recordKey = recordKey
    }

    /// The name of the record beside a kept bundle.
    static let recordName = "kept.json"

    /// How a keep checks the copy's signature.
    public enum Check: Sendable {
        /// Every file, now, sealed (a build downloaded to switch to; a caller with nobody waiting).
        case full
        /// Not now: the copy goes without a sealed team, and ``sealPending()`` checks it at the next
        /// launch (a keep made at a click: the swap, an install that kept nothing earlier).
        case later
        /// The caller checked every file of `bundle` already and nothing can change it (a mounted,
        /// read-only disk image): the record's team stands, sealed on the copy.
        case checkedSource
    }

    /// Keeps `bundle` as `build`, then prunes to the `limit` kept most recently (nil: no prune, for
    /// a build downloaded to switch to, which may be older than every kept one). `record` is what is
    /// known about it (the schemas it reads, its date); the keep adds when it was kept and, by
    /// `check`, the team it is signed by.
    public func keep(bundle: URL, build: String, limit: Int?, record: KeptRecord? = nil, check: Check = .full) throws {
        let files = FileManager.default
        if let limit, limit <= 0 { return prune(limit: 0) }
        let folder = root.appending(path: build, directoryHint: .isDirectory)
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appending(path: bundle.lastPathComponent)
        // Cloned under a name `list()` never reads, then renamed: a keep cut
        // short (the app exits for the update while it runs) never leaves a
        // partial bundle that looks like a rollback target.
        let partial = folder.appending(path: "." + bundle.lastPathComponent + ".partial")
        // APFS clone of the whole tree; a plain copy where cloning fails
        // (another volume, an old file system).
        if clonefile(bundle.path, partial.path, 0) != 0 {
            try files.copyItem(at: bundle, to: partial)
        }
        try files.moveItem(at: partial, to: target)
        var written = record ?? KeptRecord(build: build)
        written.build = build
        written.keptAt = now()
        written.seal(target, check: check, fullCheck: teamID, key: recordKey())
        // Best effort: without a record the next list checks the signature in full, as before.
        try? written.save(to: folder.appending(path: Self.recordName))
        if let limit { prune(limit: limit, keeping: build) }
    }

    /// Kept versions, newest build first. Without `teams` no signature is read (a prune, the card's
    /// label, a rollback before it picks): ``KeptVersion/teamID`` is the record's, unchecked; check
    /// the one a rollback takes with ``checkedVersion(_:)``.
    public func list(teams: Bool = true) -> [KeptVersion] {
        let files = FileManager.default
        guard let builds = try? files.contentsOfDirectory(atPath: root.path) else { return [] }
        return builds.compactMap { build -> KeptVersion? in
            let folder = root.appending(path: build, directoryHint: .isDirectory)
            guard let app = (try? files.contentsOfDirectory(atPath: folder.path))?.first(where: { $0.hasSuffix(".app") && !$0.hasPrefix(".") })
            else { return nil }
            let bundle = folder.appending(path: app, directoryHint: .isDirectory)
            let info = NSDictionary(contentsOf: bundle.appending(path: "Contents/Info.plist")) as? [String: Any] ?? [:]
            let record = KeptRecord.read(from: folder.appending(path: Self.recordName))
            let plistSchemas = (info["CmuxStoreSchemas"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.intValue }
            let kept = KeptVersion(build: info["CFBundleVersion"] as? String ?? build,
                                   shortVersion: info["CFBundleShortVersionString"] as? String ?? build,
                                   bundle: bundle, storeSchemas: plistSchemas ?? record?.trustedStoreSchemas(key: recordKey()), teamID: record?.teamID,
                                   keptAt: record?.keptAt, date: record?.date, commit: info["CMUXCommit"] as? String)
            return teams ? checkedVersion(kept, record: record) : kept
        }
        .sorted { Self.isNewer($0.build, than: $1.build) }
    }

    /// Puts a kept build's store schemas, its CLI's answer, into its record, signed, and only into a
    /// record the key vouched for before: one another process wrote stays unsigned, so its schemas
    /// never count (the next read runs the CLI again).
    func signSchemas(_ schemas: [String: Int], into record: inout KeptRecord) {
        let key = recordKey()
        guard record.storeSchemas == nil, record.isAuthentic(key: key) else { return }
        record.storeSchemas = schemas
        record.sign(key: key)
    }

    /// Records the schemas a probe read from a kept build, so a later read takes them from the record
    /// instead of running its CLI again (the install check reads every kept build on each refusal).
    public func recordSchemas(_ schemas: [String: Int], for kept: KeptVersion) {
        let file = kept.bundle.deletingLastPathComponent().appending(path: Self.recordName)
        guard var record = KeptRecord.read(from: file) else { return }
        signSchemas(schemas, into: &record)
        try? record.save(to: file)
    }

    /// The team from a quick check of a sealed bundle or a full signature check.
    public func checkedTeam(of kept: KeptVersion) -> String? {
        checkedVersion(kept).teamID
    }

    /// Checks the target's signing team and carries the seal of that check to the swap. A trusted
    /// record whose seal does not match at the current version gets a full check, and its fresh seal
    /// goes into the record.
    func checkedVersion(_ kept: KeptVersion) -> KeptVersion {
        let file = kept.bundle.deletingLastPathComponent().appending(path: Self.recordName)
        return checkedVersion(kept, record: KeptRecord.read(from: file))
    }

    private func checkedVersion(_ kept: KeptVersion, record: KeptRecord?) -> KeptVersion {
        var checked = kept
        checked.checkedSeal = nil
        guard let record, let recorded = record.teamID, let seal = record.seal, record.isAuthentic(key: recordKey()) else {
            return untrustedVersion(kept, record: record)
        }
        if seal.version == KeptSeal.currentVersion, seal == KeptSeal(bundle: kept.bundle) {
            checked.teamID = quickTeamID(kept.bundle) == recorded ? recorded : nil
            checked.checkedSeal = checked.teamID == nil ? nil : seal
            return checked
        }
        // An old or newer seal format, or a change the seal sees, such as an xattr macOS writes to a
        // file. The record's schemas are for the build it names, so the check needs that build.
        let verified = KeptSeal.verified(kept.bundle) { bundle in
            guard Self.names(record, bundle: bundle, kept: kept) else { return nil }
            return teamID(bundle)
        }
        guard let verified, verified.team == recorded else {
            checked.teamID = nil
            return checked
        }
        checked.teamID = recorded
        checked.checkedSeal = verified.seal
        rewrite(record, beside: kept.bundle) { $0.seal = verified.seal }
        return checked
    }

    /// A full check for a bundle with no trusted record. A record that names the build is signed
    /// again without its schemas, as ``sealPending(runningBuild:)`` does: a record an older build
    /// saved in the old format would otherwise cost a full check at every list.
    private func untrustedVersion(_ kept: KeptVersion, record: KeptRecord?) -> KeptVersion {
        var checked = kept
        var named = false
        let verified = KeptSeal.verified(kept.bundle) { bundle in
            named = record.map { Self.names($0, bundle: bundle, kept: kept) } ?? false
            return teamID(bundle)
        }
        checked.teamID = verified?.team
        checked.checkedSeal = verified?.seal
        if let record, let verified, named, recordKey() != nil {
            rewrite(record, beside: kept.bundle) {
                $0.storeSchemas = nil
                $0.teamID = verified.team
                $0.seal = verified.seal
            }
        }
        return checked
    }

    /// Whether `bundle` is the build `record` was written for.
    private static func names(_ record: KeptRecord, bundle: URL, kept: KeptVersion) -> Bool {
        let info = StagedUpdatePrewarm.info(bundle)
        return info?["CFBundleVersion"] as? String == record.build && kept.build == record.build
    }

    /// Changes the record after a passing full check and signs it, so the next list takes the quick
    /// check. Only while the file still holds `record`. No lock guards kept.json, so a write that
    /// races this one costs only one more full check.
    private func rewrite(_ record: KeptRecord, beside bundle: URL, _ change: (inout KeptRecord) -> Void) {
        let file = bundle.deletingLastPathComponent().appending(path: Self.recordName)
        guard var current = KeptRecord.read(from: file), current == record else { return }
        change(&current)
        current.sign(key: recordKey())
        try? current.save(to: file)
    }

    /// Checks every file of each kept build kept without a sealed team (``Check/later``) and seals
    /// it, so going back to it later is quick. Run at launch, off the main thread; the builds it
    /// sealed. A build whose check fails is recorded as failed by `runningBuild` and not checked
    /// again until another build runs (a full check of a bundle that keeps failing would cost
    /// seconds at every launch); going back to it still checks every file at the click.
    public func sealPending(runningBuild: String) -> [String] {
        list(teams: false).compactMap { kept -> String? in
            let file = kept.bundle.deletingLastPathComponent().appending(path: Self.recordName)
            var record = KeptRecord.read(from: file) ?? KeptRecord(build: kept.build)
            guard record.seal == nil, record.sealFailedBy != runningBuild else { return nil }
            // Sealing signs the record: schemas it carries unsigned (any process could have written
            // them) are dropped first, and the copy's own CLI reads them again (KeptWarmup).
            if !record.isAuthentic(key: recordKey()) { record.storeSchemas = nil }
            record.seal(kept.bundle, check: .full, fullCheck: teamID, key: recordKey())
            if record.seal == nil { record.sealFailedBy = runningBuild }
            guard (try? record.save(to: file)) != nil, record.seal != nil else { return nil }
            return kept.build
        }
    }

    /// Compares the seal from the click's check with the bundle right before the swap. It never reads
    /// the record, which any process can change or delete after the click. A target with no carried
    /// seal never passed a check, so it fails closed.
    public func stillSealed(_ kept: KeptVersion) -> Bool {
        guard let seal = kept.checkedSeal else { return false }
        return seal == KeptSeal(bundle: kept.bundle)
    }

    /// Keeps the `limit` builds kept most recently (the one just kept always among them), so the
    /// build this Mac came from stays even when a newer one was kept before it (a rollback keeps
    /// the build it left). Builds with no record count as kept long ago, newest build first.
    private func prune(limit: Int, keeping build: String? = nil) {
        let order = list(teams: false).sorted { a, b in
            if (a.build == build) != (b.build == build) { return a.build == build }
            let (x, y) = (a.keptAt ?? .distantPast, b.keptAt ?? .distantPast)
            return x != y ? x > y : Self.isNewer(a.build, than: b.build)
        }
        for old in order.dropFirst(limit) {
            try? FileManager.default.removeItem(at: old.bundle.deletingLastPathComponent())
        }
    }

    /// Removes what a keep or swap cut short left behind: a build folder with no app in it (a
    /// clone stopped half way, `.partial` only, or a swap that took the app out). Run at launch,
    /// off the main thread.
    public func sweep() -> [String] {
        let files = FileManager.default
        guard let builds = try? files.contentsOfDirectory(atPath: root.path) else { return [] }
        var removed: [String] = []
        for build in builds where !build.hasPrefix(".") {
            let folder = root.appending(path: build, directoryHint: .isDirectory)
            let entries = (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
            if !entries.contains(where: { $0.hasSuffix(".app") && !$0.hasPrefix(".") }) {
                try? files.removeItem(at: folder)
                removed.append(build)
            }
        }
        return removed
    }

    /// Numeric build order (CFBundleVersion is monotonic, R78).
    static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }
}
