@testable import CmuxNextAgentPane
import Darwin
import Foundation
import Testing

/// Real files and independent kernel leases: a new cache stands in for an app restart.
/// No test reads or sweeps the user's actual media cache.
nonisolated struct AgentPaneMediaCacheTests {
    private static let clip = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(repeating: 7, count: 64)

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "media-cache-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    @Test @MainActor func earlierMediaRemainsReadableAfter1024Grants() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AgentPaneMediaCache(root: root)
        let grants = AgentPaneMediaGrants(cache: cache)
        let original = Self.clip + Data(repeating: 42, count: 4 << 20)
        let downloaded = try #require(await cache.store(original, ext: "mp4"))
        let link = try #require(URL(string: "https://example.com/first.mp4"))
        let source = grants.grant(downloaded, for: link)
        let sourceURL = try #require(URL(string: source))

        var localGrants: [(URL, URL)] = []
        for index in 0..<1024 {
            let file = root.appending(path: "clip-\(index).mp4")
            try Self.clip.write(to: file)
            let url = try #require(URL(string: grants.grant(file)))
            localGrants.append((url, file))
        }
        // Existing players hold these URLs: opening later media must not invalidate any of them.
        for (url, file) in localGrants {
            #expect(grants.file(for: url) == file)
        }
        #expect(grants.file(for: sourceURL) == downloaded)
        #expect(grants.fetched(link) == source)
        #expect(grants.grant(downloaded) == source)
        let firstRange = await AgentPaneSchemeHandler.readSlice(of: downloaded, range: "bytes=0-")
        #expect(firstRange?.status == 206)
        #expect(firstRange?.data == original)
        let tail = await AgentPaneSchemeHandler.readSlice(of: downloaded, range: "bytes=-64")
        #expect(tail?.data == original.suffix(64))
        await cache.finish()
    }

    @Test func restartReclaimsAbandonedClipsButKeepsLiveOwnersAndRanges() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let abandoned = AgentPaneMediaCache(root: root)
        let old = try #require(await abandoned.store(Self.clip, ext: "mp4"))
        let live = AgentPaneMediaCache(root: root)
        let playing = try #require(await live.store(Self.clip, ext: "mp4"))
        // A second process starting while the first runs must not mistake either owner for an orphan.
        #expect(FileManager.default.fileExists(atPath: old.path))
        await abandoned.finish()
        let restarted = AgentPaneMediaCache(root: root)
        let fresh = try #require(await restarted.store(Self.clip, ext: "mp4"))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(!FileManager.default.fileExists(atPath: old.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: fresh) == Self.clip)
        // Exercise a NEW range read after cleanup, not a descriptor opened before the sweep.
        let slice = await AgentPaneSchemeHandler.readSlice(of: playing, range: "bytes=12-31")
        #expect(slice?.status == 206)
        #expect(slice?.data == Self.clip.subdata(in: 12..<32))
        await live.finish()
        await restarted.finish()
    }

    @Test func evictionRemovesOnlyTheOwningCachesClip() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = AgentPaneMediaCache(root: root), second = AgentPaneMediaCache(root: root)
        let own = try #require(await first.store(Self.clip, ext: "mp4"))
        let other = try #require(await second.store(Self.clip, ext: "mp4"))
        let local = root.appending(path: "user.mp4")
        try Self.clip.write(to: local)
        await first.remove(other)
        await first.remove(local)
        await first.remove(own)
        #expect(!FileManager.default.fileExists(atPath: own.path))
        #expect(try Data(contentsOf: other) == Self.clip)
        #expect(try Data(contentsOf: local) == Self.clip)
        await first.finish()
        await second.finish()
    }

    @Test func legacyFilesUnknownEntriesAndSymlinksAreNeverSwept() async throws {
        let root = try fixture(), outside = try fixture()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let legacy = root.appending(path: UUID().uuidString.lowercased() + ".mp4")
        let target = outside.appending(path: "precious.mp4")
        try Self.clip.write(to: legacy)
        try Self.clip.write(to: target)
        let old = AgentPaneMediaCache(root: root)
        let file = try #require(await old.store(Self.clip, ext: "mp4"))
        let owner = file.deletingLastPathComponent()
        let unknown = owner.appending(path: "keep.txt")
        try Data("unknown".utf8).write(to: unknown)
        let symlink = owner.appending(path: UUID().uuidString.lowercased() + ".mp4")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
        let linkedOwner = root.appending(path: "v1-" + UUID().uuidString.lowercased())
        try FileManager.default.createSymbolicLink(at: linkedOwner, withDestinationURL: outside)
        await old.finish()
        let next = AgentPaneMediaCache(root: root)
        _ = try #require(await next.store(Self.clip, ext: "mp4"))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: legacy) == Self.clip)
        #expect(try Data(contentsOf: target) == Self.clip)
        #expect(try Data(contentsOf: unknown) == Data("unknown".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: symlink.path) == target.path)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: linkedOwner.path) == outside.path)
        await next.finish()
    }

    @Test func missingOrInvalidOwnershipProofPreservesClips() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = AgentPaneMediaCache(root: root)
        let file = try #require(await old.store(Self.clip, ext: "mp4"))
        await old.finish()
        let lease = root.appending(path: "." + file.deletingLastPathComponent().lastPathComponent + ".lock")
        try FileManager.default.removeItem(at: lease)
        let next = AgentPaneMediaCache(root: root)
        _ = try #require(await next.store(Self.clip, ext: "mp4"))
        #expect(try Data(contentsOf: file) == Self.clip)
        await next.finish()
    }

    @Test func rejectsUnsafeRootsAndExtensionsAndKeepsPrivatePermissions() async throws {
        let root = try fixture(), target = try fixture()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: target)
        }
        let linkedRoot = root.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: target)
        let refused = AgentPaneMediaCache(root: linkedRoot)
        #expect(await refused.store(Self.clip, ext: "mp4") == nil)
        let cache = AgentPaneMediaCache(root: root)
        #expect(await cache.store(Self.clip, ext: "../../escape") == nil)
        #expect(await cache.store(Data("not media".utf8), ext: "mp4") == nil)
        let file = try #require(await cache.store(Self.clip, ext: "mp4"))
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        let folderMode = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
        #expect(folderMode == 0o700)
        await cache.finish()
        #expect(await cache.store(Self.clip, ext: "mp4") == nil)
    }

    @Test func concurrentOwnersDoNotReclaimOneAnother() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let owners = (0..<8).map { _ in AgentPaneMediaCache(root: root) }
        let files = await withTaskGroup(of: URL?.self, returning: [URL].self) { group in
            for owner in owners { group.addTask { await owner.store(Self.clip, ext: "mp4") } }
            var files: [URL] = []
            for await file in group { if let file { files.append(file) } }
            return files
        }
        #expect(files.count == owners.count)
        #expect(Set(files.map { $0.deletingLastPathComponent() }).count == owners.count)
        for file in files { #expect(try Data(contentsOf: file) == Self.clip) }
        for owner in owners { await owner.finish() }
    }

    @Test @MainActor func mediaGrantsBoundFilesTokensRemotesAndLinksWithLRU() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AgentPaneMediaCache(root: root)
        let grants = AgentPaneMediaGrants(cache: cache, capacity: 3, remoteCapacity: 2)

        func makeFile(_ name: String) throws -> URL {
            let file = root.appending(path: name)
            try Self.clip.write(to: file)
            return file
        }
        let f1 = try makeFile("1.mp4"), f2 = try makeFile("2.mp4"), f3 = try makeFile("3.mp4")
        let f4 = try makeFile("4.mp4"), f5 = try makeFile("5.mp4"), f6 = try makeFile("6.mp4")

        let l1 = try #require(URL(string: "https://example.com/1.mp4"))
        let u1 = try #require(URL(string: grants.grant(f1, for: l1)))
        let u2 = try #require(URL(string: grants.grant(f2)))
        let u3 = try #require(URL(string: grants.grant(f3)))
        #expect(grants.files.count == 3 && grants.tokens.count == 3)

        // Touch f1 so f2 is least recently used and gets evicted when f4 arrives.
        #expect(grants.file(for: u1) == f1)
        let u4 = try #require(URL(string: grants.grant(f4)))
        #expect(grants.files.count == 3 && grants.tokens.count == 3)
        #expect(grants.file(for: u2) == nil, "LRU file grant was evicted")
        #expect(grants.file(for: u1) == f1 && grants.file(for: u3) == f3 && grants.file(for: u4) == f4)

        // Evicting f1 also drops its link mapping so fetched(_:) never returns a dead URL.
        _ = grants.grant(f5)
        _ = grants.grant(f6)
        #expect(grants.file(for: u1) == nil)
        #expect(grants.fetched(l1) == nil)

        // Links are independently capped at capacity with LRU eviction.
        let la = try #require(URL(string: "https://example.com/a.mp4"))
        let lb = try #require(URL(string: "https://example.com/b.mp4"))
        let lc = try #require(URL(string: "https://example.com/c.mp4"))
        let ld = try #require(URL(string: "https://example.com/d.mp4"))
        _ = grants.grant(f4, for: la)
        _ = grants.grant(f5, for: lb)
        _ = grants.grant(f6, for: lc)
        #expect(grants.fetched(la) != nil)
        _ = grants.grant(f6, for: ld)
        #expect(grants.links.count == 3)
        #expect(grants.fetched(lb) == nil, "LRU link entry was evicted")
        #expect(grants.fetched(la) != nil && grants.fetched(lc) != nil && grants.fetched(ld) != nil)

        // Remote media grants are bounded by remoteCapacity with LRU eviction.
        let chunkJSON = try JSONSerialization.data(withJSONObject: [
            "offset": 0, "size": Self.clip.count, "identity": "id-1",
            "data": Self.clip.base64EncodedString(), "mimeType": "video/mp4",
        ])
        let stubRead: AgentPaneRemoteMedia.Read = { _, _, _, _ in chunkJSON }
        let r1 = try #require(await AgentPaneRemoteMedia.open("/tmp/r1.mp4", read: stubRead))
        let r2 = try #require(await AgentPaneRemoteMedia.open("/tmp/r2.mp4", read: stubRead))
        let r3 = try #require(await AgentPaneRemoteMedia.open("/tmp/r3.mp4", read: stubRead))
        let ru1 = try #require(URL(string: grants.grant(r1)))
        let ru2 = try #require(URL(string: grants.grant(r2)))
        #expect(grants.remotes.count == 2)
        #expect(grants.remote(for: ru1) === r1)
        let ru3 = try #require(URL(string: grants.grant(r3)))
        #expect(grants.remotes.count == 2)
        #expect(grants.remote(for: ru2) == nil, "LRU remote media grant was evicted")
        #expect(grants.remote(for: ru1) === r1 && grants.remote(for: ru3) === r3)

        await cache.finish()
    }
}
