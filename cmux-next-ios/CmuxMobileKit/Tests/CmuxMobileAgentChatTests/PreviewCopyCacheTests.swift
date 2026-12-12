import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// A file opened again is not sent again while the Mac says it is the same file, and a kept copy
/// is never shown once the Mac says it is another (PROTOCOL.md `file-preview`, "Ranges").
@Suite struct PreviewCopyCacheTests {
    /// The Mac's `file-preview` for one path: the file's bytes and tag now, and what each open asked.
    final class Mac: MacLink, @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Data
        private var tag: String?
        private var opens: [[String: String]] = []
        private var sent = 0

        init(_ bytes: Data, tag: String?) { (self.bytes, self.tag) = (bytes, tag) }

        var transport: TransportKind { .wireGuard }
        var states: AsyncStream<LinkState> { AsyncStream { $0.finish() } }
        var asked: [[String: String]] { lock.withLock { opens } }
        /// File bytes that crossed the link.
        var bytesSent: Int { lock.withLock { sent } }
        func write(_ bytes: Data, tag: String?) { lock.withLock { (self.bytes, self.tag) = (bytes, tag) } }

        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { () -> any LinkChannel in
                opens.append(args)
                // A Mac without tags is an older one: it knows no `length` and sends the whole file.
                let headerOnly = args["length"] == "0" && tag != nil
                var header = "{\"size\":\(bytes.count),\"offset\":0,\"modified\":1"
                if let tag { header += ",\"tag\":\"\(tag)\"" }
                if headerOnly { header += ",\"length\":0" }
                header += "}"
                if !headerOnly { sent += bytes.count }
                return PreviewStorageTests.Channel(headerOnly ? [Data(header.utf8)] : [Data(header.utf8), bytes])
            }
        }
        func ping() async throws -> UInt32 { 0 }
        func close() async {}
    }

    struct Rig {
        let store = PreviewStorageTests.store()
        let kept = PreviewCopyCache(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-kept-test-\(UUID().uuidString)"), limitBytes: 1000, largestBytes: 600)
        let artifact = TerminalArtifact(reference: "/demo/notes.txt", kind: .text)

        func read(_ mac: Mac, scope: String? = "account/mac") async throws -> Data {
            let file = try await LinkFileArtifactSource.read(path: artifact.reference, over: mac, macName: "Mac", for: artifact,
                                                             capacity: { _ in Int64.max }, store: store, keptFor: scope, kept: kept)
            return try Data(contentsOf: file.url)
        }

        func remove() {
            try? FileManager.default.removeItem(at: store.root)
            try? FileManager.default.removeItem(at: kept.root)
        }
    }

    @Test func aFileOpenedAgainIsNotSentAgain() async throws {
        let rig = Rig()
        defer { rig.remove() }
        let bytes = Data(repeating: 7, count: 500)
        let mac = Mac(bytes, tag: "t1")
        #expect(try await rig.read(mac) == bytes)
        #expect(try await rig.read(mac) == bytes)
        #expect(try await rig.read(mac) == bytes)
        // One read of the file; the two after it asked for the header alone.
        #expect(mac.bytesSent == 500)
        #expect(mac.asked.map { $0["length"] } == [nil, "0", "0"])
    }

    @Test func aChangedFileIsReadAgainAndTheOldCopyIsNeverShown() async throws {
        let rig = Rig()
        defer { rig.remove() }
        let mac = Mac(Data(repeating: 1, count: 300), tag: "t1")
        #expect(try await rig.read(mac) == Data(repeating: 1, count: 300))
        // Same size, other bytes: only the tag tells.
        mac.write(Data(repeating: 2, count: 300), tag: "t2")
        #expect(try await rig.read(mac) == Data(repeating: 2, count: 300))
        // And the new one is what is kept now.
        #expect(try await rig.read(mac) == Data(repeating: 2, count: 300))
        #expect(mac.bytesSent == 600)
    }

    @Test func anOlderMacOrAnUnknownOwnerKeepsNothing() async throws {
        let rig = Rig()
        defer { rig.remove() }
        let bytes = Data(repeating: 3, count: 100)
        let older = Mac(bytes, tag: nil)
        #expect(try await rig.read(older) == bytes)
        #expect(try await rig.read(older) == bytes)
        #expect(older.bytesSent == 200)
        #expect(older.asked.allSatisfy { $0["length"] == nil })
        let mac = Mac(bytes, tag: "t1")
        #expect(try await rig.read(mac, scope: nil) == bytes)
        #expect(try await rig.read(mac, scope: nil) == bytes)
        #expect(mac.bytesSent == 200)
    }

    @Test func oneOwnersCopyIsNeverAnothers() async throws {
        let rig = Rig()
        defer { rig.remove() }
        let mine = Mac(Data(repeating: 4, count: 100), tag: "same-tag")
        #expect(try await rig.read(mine, scope: "alice/mac") == Data(repeating: 4, count: 100))
        // Another account's Mac with the same path and even the same tag: its own bytes.
        let theirs = Mac(Data(repeating: 5, count: 100), tag: "same-tag")
        #expect(try await rig.read(theirs, scope: "bob/mac") == Data(repeating: 5, count: 100))
        #expect(theirs.bytesSent == 100)
    }

    @Test func theKeptCopiesStayUnderTheirLimitAndSignOutForgetsThem() async throws {
        let rig = Rig()
        defer { rig.remove() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 9, count: 400).write(to: file)
        for name in ["a", "b", "c"] {
            rig.kept.keep(scope: "s", path: "/\(name)", size: 400, tag: "t", from: file)
        }
        // 1,000 bytes hold two of the three; the one kept first went.
        #expect(rig.kept.kept(scope: "s", path: "/a") == nil)
        #expect(rig.kept.kept(scope: "s", path: "/c")?.size == 400)
        // Past the largest file kept: not kept at all.
        try Data(repeating: 9, count: 601).write(to: file)
        rig.kept.keep(scope: "s", path: "/big", size: 601, tag: "t", from: file)
        #expect(rig.kept.kept(scope: "s", path: "/big") == nil)
        rig.kept.clear()
        #expect(rig.kept.kept(scope: "s", path: "/c") == nil)
    }
}
