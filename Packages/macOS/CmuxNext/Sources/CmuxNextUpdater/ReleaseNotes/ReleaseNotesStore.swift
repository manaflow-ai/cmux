import CmuxNextCompat
public import Foundation

/// Fetches, verifies and caches signed release notes (R114 changelog).
/// Notes live next to the build's appcast: `<feed folder>/notes/<build>.json`
/// and `.sig`. Only notes whose signature verifies are cached or returned;
/// a build's notes come from the cache once verified, the index and
/// announcements from the network first; offline, the cache answers.
nonisolated public struct ReleaseNotesStore: Sendable {
    public let notesBase: URL
    public let cache: URL
    public let publicKey: String
    private let fetcher: any AppcastFetching

    /// - Parameter feedURL: the build's appcast URL; notes sit in its folder.
    public init?(feedURL: String, cache: URL, publicKey: String = ContentSignature.publicKey,
                 fetcher: any AppcastFetching = URLSessionAppcastFetcher()) {
        guard let feed = URL(string: feedURL), feed.scheme == "https" || feed.host == "127.0.0.1" || feed.host == "localhost"
        else { return nil }
        notesBase = feed.deletingLastPathComponent().appending(path: "notes", directoryHint: .isDirectory)
        self.cache = cache
        self.publicKey = publicKey
        self.fetcher = fetcher
    }

    /// The verified notes of `build`: cached once verified (a build's notes never
    /// change), else fetched.
    @concurrent
    public func notes(for build: String) async -> ReleaseNotes? {
        guard Self.isSafeName(build), let data = await verified("\(build).json", cacheFirst: true),
              var notes = try? JSONDecoder().decode(ReleaseNotes.self, from: data), notes.build == build else { return nil }
        // Older notes carry only commit subjects: readers (the changelog page) get titles with PRs.
        notes.items = notes.changeItems
        return notes
    }

    /// The verified index of recent builds (newest first), fresh or cached.
    @concurrent
    public func index() async -> [ReleaseNotesIndexEntry] {
        guard let data = await verified("index.json") else { return [] }
        return Self.builds(in: data)
    }

    /// The verified index this store last fetched and kept on disk, with no network call; empty when
    /// none verifies. The Updated card reads it first after a relaunch: the network's index answered
    /// about 2.5 s after the relaunch, after the card had drawn (Leo 2026-11-04: "i feel like the
    /// restarted after nightly update does too many layout shifts/flicker renderings").
    @concurrent
    public func cachedIndex() async -> [ReleaseNotesIndexEntry] {
        guard let data = cached("index.json") else { return [] }
        return Self.builds(in: data)
    }

    private static func builds(in data: Data) -> [ReleaseNotesIndexEntry] {
        struct Index: Decodable { var builds: [ReleaseNotesIndexEntry] }
        return (try? JSONDecoder().decode(Index.self, from: data))?.builds ?? []
    }

    /// The verified announcement cards (`notes/announcements.json`), fresh or cached.
    @concurrent
    public func announcements() async -> [Announcement] {
        struct Feed: Decodable { var items: [Announcement] }
        guard let data = await verified("announcements.json"), let feed = try? JSONDecoder().decode(Feed.self, from: data) else { return [] }
        return feed.items
    }

    /// The verified kill-switch document (`notes/flags.envelope.json`, falling back to legacy
    /// `notes/flags.json` + `.sig` only on HTTP 404/410 until the one-way envelope ratchet arms),
    /// fresh or cached; nil when neither verifies, which turns nothing off.
    @concurrent
    public func flags() async -> KillSwitchDocument? {
        guard let armed = flagsEnvelopeRatchetArmed() else { return nil }
        let existing = cachedFlags(armed: armed)
        let seqFloor = existing ?? cachedFlags(armed: armed, now: Date(timeIntervalSince1970: 0))
        let envelopeError: (any Error)?
        do {
            let envelope = try await fetcher.fetch(notesBase.appending(path: "flags.envelope.json"))
            if let (doc, _) = verifiedFlagsEnvelope(envelope),
               Self.isMonotonicSeq(candidate: doc, existing: seqFloor),
               armFlagsEnvelopeRatchet() {
                do {
                    try FileManager.checked.createDirectory(at: cache, withIntermediateDirectories: true)
                    try envelope.blockingWrite(to: cache.appending(path: "flags.envelope.json"), options: .atomic)
                } catch {
                    return existing
                }
                return doc
            }
            return existing
        } catch {
            envelopeError = error
        }
        if armed { return existing }
        guard let envelopeError, Self.isNotFoundError(envelopeError) else { return existing }
        async let fetchedData = try? fetcher.fetch(notesBase.appending(path: "flags.json"))
        async let fetchedSignature = try? fetcher.fetch(notesBase.appending(path: "flags.json.sig"))
        if let data = await fetchedData, let sig = await fetchedSignature,
           data.count <= WebUpdatePointer.maximumEnvelopeBytes,
           let text = String(data: sig, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           ContentSignature.verify(data, signature: text, publicKey: publicKey),
           let doc = KillSwitchDocument(data: data),
           Self.isMonotonicSeq(candidate: doc, existing: seqFloor) {
            try? FileManager.checked.createDirectory(at: cache, withIntermediateDirectories: true)
            // Write the signature before the payload so a crash between writes never pairs new data with an old signature.
            try? sig.blockingWrite(to: cache.appending(path: "flags.json.sig"), options: .atomic)
            try? data.blockingWrite(to: cache.appending(path: "flags.json"), options: .atomic)
            return doc
        }
        return existing
    }

    private static func isNotFoundError(_ error: any Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .fileDoesNotExist {
            return true
        }
        if let parseError = error as? AppcastParseError {
            return parseError.message == "feed returned HTTP 404" || parseError.message == "feed returned HTTP 410"
        }
        return false
    }

    private static let flagsEnvelopePurpose = "cmux-feature-flags"
    private static let flagsUpgradeRatchetScope = "feature-flags"
    private static let flagsUpgradeRatchetFile = "flags-envelope-ratchet.json"
    private static let maxRatchetBytes = 64 * 1024

    private static func isMonotonicSeq(candidate: KillSwitchDocument, existing: KillSwitchDocument?) -> Bool {
        guard let prev = existing?.seq else { return true }
        guard let next = candidate.seq else { return false }
        return next >= prev
    }

    /// Reads all armed scopes from the one-way envelope upgrade ratchet; returns `nil` (fail closed)
    /// on symlink, non-regular file, oversized file, or corrupt JSON.
    private func readFlagsEnvelopeRatchetScopes() -> Set<String>? {
        let url = cache.appending(path: Self.flagsUpgradeRatchetFile)
        let path = url.path(percentEncoded: false)
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.checked.attributesOfItem(atPath: path)
        } catch {
            let nsError = error as NSError
            if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT)) { return [] }
            return nil
        }
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, size <= Self.maxRatchetBytes else { return nil }
        guard let data = try? Data(blockingContentsOf: url) else { return nil }
        nonisolated struct RatchetFile: Decodable {
            let schema: Int
            let armed: [String]
        }
        guard let parsed = try? JSONDecoder().decode(RatchetFile.self, from: data), parsed.schema == 1 else { return nil }
        return Set(parsed.armed)
    }

    private func flagsEnvelopeRatchetArmed() -> Bool? {
        readFlagsEnvelopeRatchetScopes()?.contains(Self.flagsUpgradeRatchetScope)
    }

    private func armFlagsEnvelopeRatchet() -> Bool {
        guard var scopes = readFlagsEnvelopeRatchetScopes() else { return false }
        if scopes.contains(Self.flagsUpgradeRatchetScope) { return true }
        scopes.insert(Self.flagsUpgradeRatchetScope)
        let url = cache.appending(path: Self.flagsUpgradeRatchetFile)
        nonisolated struct RatchetOut: Encodable {
            let schema: Int
            let armed: [String]
        }
        guard let payload = try? JSONEncoder().encode(RatchetOut(schema: 1, armed: scopes.sorted())),
              payload.count <= Self.maxRatchetBytes else { return false }
        do {
            try FileManager.checked.createDirectory(at: cache, withIntermediateDirectories: true)
            try payload.blockingWrite(to: url, options: .atomic)
            try? FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
            return true
        } catch {
            return false
        }
    }

    private func verifiedFlagsEnvelope(_ data: Data, now: Date = Date()) -> (KillSwitchDocument, Data)? {
        guard data.count <= WebUpdatePointer.maximumEnvelopeBytes,
              let keyRaw = WebUpdatePointer.canonicalBase64Decode(publicKey), keyRaw.count == 32,
              let envelope = try? JSONDecoder().decode(WebUpdatePointer.Envelope.self, from: data),
              envelope.schema == 1,
              envelope.signatures.count <= 32,
              let payload = WebUpdatePointer.canonicalBase64Decode(envelope.payload)
        else { return nil }
        var seenKeyIDs = Set<String>()
        for sig in envelope.signatures {
            guard seenKeyIDs.insert(sig.keyID).inserted else { return nil }
        }
        let expectedID = WebUpdateKeys.id(of: keyRaw)
        let signed = envelope.signatures.contains { sig in
            sig.alg == nil && sig.keyID == expectedID && ContentSignature.verify(payload, signature: sig.sig, publicKey: publicKey)
        }
        guard signed, let payloadText = String(data: payload, encoding: .utf8) else { return nil }
        if WebUpdateKeys.libraryChecksPartners {
            guard let envelopeText = String(data: data, encoding: .utf8),
                  let keysData = try? JSONSerialization.data(withJSONObject: ["keys": [["id": expectedID, "ed25519": publicKey]]]),
                  let keysText = String(data: keysData, encoding: .utf8)
            else { return nil }
            let pqRatchet = cache.appending(path: "pq-ratchet.json").path(percentEncoded: false)
            let opened = UpdaterRust.call(WebUpdateKeys.openOp, ["envelope": envelopeText, "keys": keysText, "ratchet": pqRatchet]) as? [String: Any]
            guard opened?["ok"] as? Bool == true,
                  let rustPayload = opened?["payload"] as? String,
                  rustPayload == payloadText else { return nil }
        }
        nonisolated struct EnvelopeHeader: Decodable {
            let schema: Int
            let purpose: String
        }
        guard let header = try? JSONDecoder().decode(EnvelopeHeader.self, from: payload),
              header.schema == 1, header.purpose == Self.flagsEnvelopePurpose,
              let doc = KillSwitchDocument(data: payload, now: now)
        else { return nil }
        return (doc, payload)
    }

    private func cachedFlags(armed: Bool, now: Date = Date()) -> KillSwitchDocument? {
        let envURL = cache.appending(path: "flags.envelope.json")
        if let envData = try? Data(blockingContentsOf: envURL) {
            return verifiedFlagsEnvelope(envData, now: now)?.0
        }
        if armed { return nil }
        guard let data = cached("flags.json") else { return nil }
        return KillSwitchDocument(data: data, now: now)
    }

    /// The file and its signature, fetched together from the network (cached
    /// once verified), else the cached pair, verified again. `cacheFirst`
    /// (a build's notes, which never change) answers from the verified cache
    /// and fetches only when it misses, so What's New opens inside its paint hold.
    @concurrent
    private func verified(_ name: String, cacheFirst: Bool = false) async -> Data? {
        if cacheFirst, let data = cached(name) { return data }
        async let fetchedData = try? fetcher.fetch(notesBase.appending(path: name))
        async let fetchedSignature = try? fetcher.fetch(notesBase.appending(path: name + ".sig"))
        if let data = await fetchedData, let sig = await fetchedSignature,
           let text = String(data: sig, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           ContentSignature.verify(data, signature: text, publicKey: publicKey) {
            try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            // Write the signature before the payload so a crash between writes never pairs new data with an old signature.
            try? sig.write(to: cache.appending(path: name + ".sig"), options: .atomic)
            try? data.write(to: cache.appending(path: name), options: .atomic)
            return data
        }
        return cacheFirst ? nil : cached(name)
    }

    /// The cached pair, when its signature still verifies.
    private func cached(_ name: String) -> Data? {
        // concurrency-allow: called from @concurrent verified(_:) and cachedIndex(), never on the main thread; small cached files.
        guard let data = try? Data(contentsOf: cache.appending(path: name)),
              // concurrency-allow: called from @concurrent verified(_:) and cachedIndex(), never on the main thread; small cached files.
              let sig = try? String(contentsOf: cache.appending(path: name + ".sig"), encoding: .utf8),
              ContentSignature.verify(data, signature: sig.trimmingCharacters(in: .whitespacesAndNewlines), publicKey: publicKey)
        else { return nil }
        return data
    }

    /// The checked media of these notes (cx-urd.61.1), cached beside them, fetched with a short
    /// deadline; `bundledDirectories` hold the app's reviewed What's New media.
    public func media(bundledDirectories: [URL]) -> ReleaseMediaStore {
        ReleaseMediaStore(cache: cache.appending(path: "media", directoryHint: .isDirectory), bundledDirectories: bundledDirectories)
    }

    /// Build numbers only: never a path.
    static func isSafeName(_ build: String) -> Bool {
        !build.isEmpty && build.allSatisfy { $0.isNumber || $0 == "." }
    }
}

/// One build in `notes/index.json`.
nonisolated public struct ReleaseNotesIndexEntry: Codable, Equatable, Sendable {
    public var build: String
    public var shortVersion: String
    public var date: String
    public var highlights: Int
    /// The commit the build was cut from (`head`; older indexes lack it).
    public var head: String?

    public init(build: String, shortVersion: String, date: String, highlights: Int, head: String? = nil) {
        self.build = build
        self.shortVersion = shortVersion
        self.date = date
        self.highlights = highlights
        self.head = head
    }
}

/// In-memory cache of loaded update-span release notes, owned by ``UpdaterService`` so newly opened
/// windows hydrate the sidebar's Updated card synchronously instead of flashing loading dots.
@MainActor
public final class UpdateSpanNotesCache {
    nonisolated public struct Key: Hashable, Sendable {
        public let notesBase: URL
        public let cache: URL
        public let publicKey: String
        public let span: String

        public init(store: ReleaseNotesStore, span: String) {
            self.notesBase = store.notesBase
            self.cache = store.cache
            self.publicKey = store.publicKey
            self.span = span
        }
    }

    nonisolated public struct Entry: Sendable {
        public let notes: [ReleaseNotes]
        public let loadedAt: ContinuousClock.Instant

        public init(notes: [ReleaseNotes], loadedAt: ContinuousClock.Instant = .now) {
            self.notes = notes
            self.loadedAt = loadedAt
        }
    }

    private var entries: [Key: Entry] = [:]

    public init() {}

    public func entry(for key: Key) -> Entry? { entries[key] }

    public func store(_ notes: [ReleaseNotes], for key: Key, at now: ContinuousClock.Instant = .now) {
        entries[key] = Entry(notes: notes, loadedAt: now)
    }
}
