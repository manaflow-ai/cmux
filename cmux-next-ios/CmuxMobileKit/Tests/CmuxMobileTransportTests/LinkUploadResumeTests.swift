#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import CmuxMobileTransport

/// An upload goes on after its link drops (PROTOCOL.md `upload-resume`): the next link sends only
/// what the Mac does not hold, and the Mac saves the file only when its bytes are the phone's.
@Suite struct LinkUploadResumeTests {
    /// The Mac's `upload-resume` service as hostd serves it (`upload_resume.rs`), across links: it
    /// keeps what arrived per upload id, says how much it holds first, and checks the hash at the end.
    final class ResumeMac: @unchecked Sendable {
        private let lock = NSLock()
        private var parts: [String: Data] = [:]
        private var savedPaths: [String: String] = [:]
        private var remainingCuts: [Int]
        private(set) var offsets: [Int] = []
        private(set) var services: [String] = []
        private(set) var saves = 0
        /// An older Mac: it has no `upload-resume`.
        let older: Bool

        /// `cuts`: the bytes each next channel takes before its link drops.
        init(cuts: [Int] = [], older: Bool = false) {
            remainingCuts = cuts
            self.older = older
        }

        var saved: [Data] { lock.withLock { Array(parts.filter { savedPaths[$0.key] != nil }.values) } }
        var seen: (offsets: [Int], services: [String], saves: Int) { lock.withLock { (offsets, services, saves) } }

        func open(service: String, args: [String: String]) throws -> Channel {
            try lock.withLock { () throws -> Channel in
                services.append(service)
                if service == "upload-resume", older { throw LinkError(code: "unknown_service", message: "no such service") }
                let id = args["id"] ?? "plain"
                let held = service == "upload-resume" ? parts[id]?.count ?? 0 : 0
                if service == "upload-resume" { offsets.append(held) } else { parts[id] = Data() }
                let cut = remainingCuts.isEmpty ? nil : remainingCuts.removeFirst()
                return Channel(mac: self, id: id, resumable: service == "upload-resume", size: Int(args["size"] ?? "") ?? 0,
                               hash: args["sha256"], cutAfter: cut)
            }
        }

        fileprivate func append(_ data: Data, to id: String) { lock.withLock { parts[id, default: Data()].append(data) } }
        fileprivate func held(_ id: String) -> Int { lock.withLock { parts[id]?.count ?? 0 } }

        fileprivate func finish(_ id: String, size: Int, hash: String?) -> Data {
            lock.withLock { () -> Data in
                if let path = savedPaths[id] { return Data(#"{"path":"\#(path)","size":\#(size)}"#.utf8) }
                let bytes = parts[id] ?? Data()
                if let hash, SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() != hash {
                    parts[id] = nil
                    return Data(#"{"error":"hash_mismatch","message":"send it again"}"#.utf8)
                }
                saves += 1
                savedPaths[id] = "/w/uploads/\(id)"
                return Data(#"{"path":"/w/uploads/\#(id)","size":\#(size)}"#.utf8)
            }
        }

        /// Flips one held byte, as a part damaged on the Mac's disk.
        func damage() { lock.withLock { for key in parts.keys { parts[key]?[0] ^= 0xff } } }

        final class Channel: LinkChannel, @unchecked Sendable {
            let id: UInt32 = 7
            let mac: ResumeMac
            let upload: String
            let resumable: Bool
            let size: Int
            let hash: String?
            private let lock = NSLock()
            private var cutAfter: Int?
            private var taken = 0
            private var cut = false
            private var saidOffset = false
            private var answered = false

            init(mac: ResumeMac, id: String, resumable: Bool, size: Int, hash: String?, cutAfter: Int?) {
                (self.mac, upload, self.resumable, self.size, self.hash, self.cutAfter) = (mac, id, resumable, size, hash, cutAfter)
            }

            func send(_ data: Data) async throws {
                let room: Int? = lock.withLock { () -> Int? in
                    guard !cut else { return 0 }
                    guard let cutAfter else { return nil }
                    return max(0, cutAfter - taken)
                }
                // A cut link delivered part of this write and nothing after it.
                let delivered = room.map { data.prefix($0) } ?? data
                mac.append(Data(delivered), to: upload)
                lock.withLock { taken += delivered.count }
                if delivered.count < data.count {
                    lock.withLock { cut = true }
                    throw LinkError(code: "closed", message: "the link dropped")
                }
            }

            func receive() async throws -> Data? {
                let step: Int = lock.withLock { () -> Int in
                    if cut { return 0 }
                    if resumable, !saidOffset { saidOffset = true; return 1 }
                    if !answered { answered = true; return 2 }
                    return 0
                }
                switch step {
                case 1: return Data(#"{"offset":\#(mac.held(upload))}"#.utf8)
                case 2:
                    guard mac.held(upload) == size else { return nil }
                    return mac.finish(upload, size: size, hash: hash)
                default: return nil
                }
            }

            func close(code: String, reason: String) async {}
        }
    }

    final class Link: MacLink, @unchecked Sendable {
        let transport: TransportKind = .webRTC
        let states = AsyncStream<LinkState> { $0.finish() }
        let mac: ResumeMac
        init(_ mac: ResumeMac) { self.mac = mac }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel { try mac.open(service: service, args: args) }
        func ping() async throws -> UInt32 { 1 }
        func close() async {}
    }

    static func bytes(_ count: Int, seed: UInt64) -> Data {
        var state = seed
        return Data((0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 33)
        })
    }

    static func resume(_ mac: ResumeMac, progress: (@Sendable (Int, Int) -> Void)? = nil) -> LinkUpload.Resume {
        var resume = LinkUpload.Resume(relink: { Link(mac) }, progress: progress)
        resume.idleWait = .milliseconds(1)
        return resume
    }

    /// Cut three times at arbitrary bytes: each next link sends from what the Mac holds, the saved
    /// bytes are the file's, and it is saved once.
    @Test func anUploadGoesOnFromWhatTheMacHoldsAfterEachDrop() async throws {
        let data = Self.bytes(LinkUpload.chunkBytes * 5 + 77, seed: 1)
        let mac = ResumeMac(cuts: [100_000, 300_001, 1])
        let reported = Reported()
        let path = try await LinkUpload.upload(.data(data), name: "clip.mov", cwd: nil, over: Link(mac),
                                               resume: Self.resume(mac) { sent, size in reported.add(sent, size) })
        #expect(path.hasPrefix("/w/uploads/"))
        #expect(mac.saved == [data])
        #expect(mac.seen.offsets == [0, 100_000, 400_001, 400_002])
        #expect(mac.seen.saves == 1)
        // Progress only moves forward across the drops and ends at the size.
        #expect(reported.values.map(\.0) == reported.values.map(\.0).sorted())
        #expect(reported.values.last?.0 == data.count)
        #expect(reported.values.allSatisfy { $0.1 == data.count })
    }

    /// A file on disk is read from the Mac's offset, not from its start, after a drop.
    @Test func aFileGoesOnFromItsOffset() async throws {
        let data = Self.bytes(LinkUpload.chunkBytes * 3 + 5, seed: 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bin")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let mac = ResumeMac(cuts: [LinkUpload.chunkBytes + 9])
        _ = try await LinkUpload.upload(.file(url), name: "a.bin", cwd: nil, over: Link(mac), resume: Self.resume(mac))
        #expect(mac.saved == [data])
        #expect(mac.seen.offsets == [0, LinkUpload.chunkBytes + 9])
    }

    /// An older Mac has no `upload-resume`: the file goes the plain way, once.
    @Test func anOlderMacGetsThePlainUpload() async throws {
        let data = Self.bytes(LinkUpload.chunkBytes * 2, seed: 3)
        let mac = ResumeMac(older: true)
        let path = try await LinkUpload.upload(.data(data), name: "a.bin", cwd: nil, over: Link(mac), resume: Self.resume(mac))
        #expect(path == "/w/uploads/plain")
        #expect(mac.seen.services == ["upload-resume", "upload"])
    }

    /// A small upload has nothing to go on from: it never asks for the resumable service.
    @Test func aSmallUploadGoesThePlainWay() async throws {
        let mac = ResumeMac()
        _ = try await LinkUpload.upload(.data(Data(repeating: 1, count: 1000)), name: "a.txt", cwd: nil, over: Link(mac),
                                        resume: Self.resume(mac))
        #expect(mac.seen.services == ["upload"])
    }

    /// Bytes damaged on the Mac are never saved: the Mac drops them and the whole file goes again.
    @Test func damagedBytesAreSentAgainAndNeverSaved() async throws {
        let data = Self.bytes(LinkUpload.chunkBytes * 2 + 1, seed: 4)
        let mac = ResumeMac(cuts: [50_000])
        let damaged = Damage(mac)
        var resume = LinkUpload.Resume(relink: { damaged.once(); return Link(mac) })
        resume.idleWait = .milliseconds(1)
        _ = try await LinkUpload.upload(.data(data), name: "a.bin", cwd: nil, over: Link(mac), resume: resume)
        #expect(mac.saved == [data])
        #expect(mac.seen.offsets == [0, 50_000, 0])
    }

    /// A link that never comes back fails the upload instead of waiting for ever.
    @Test func anUploadWhoseLinkNeverReturnsFails() async throws {
        let data = Self.bytes(LinkUpload.chunkBytes * 2, seed: 5)
        let mac = ResumeMac(cuts: [10])
        var resume = LinkUpload.Resume(relink: { nil })
        resume.idleWait = .milliseconds(1)
        await #expect(throws: LinkUpload.Failure.self) {
            _ = try await LinkUpload.upload(.data(data), name: "a.bin", cwd: nil, over: Link(mac), resume: resume)
        }
        #expect(mac.seen.saves == 0)
    }

    final class Reported: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(Int, Int)] = []
        func add(_ sent: Int, _ size: Int) { lock.withLock { all.append((sent, size)) } }
        var values: [(Int, Int)] { lock.withLock { all } }
    }

    final class Damage: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        let mac: ResumeMac
        init(_ mac: ResumeMac) { self.mac = mac }
        func once() {
            let first = lock.withLock { () -> Bool in defer { done = true }; return !done }
            if first { mac.damage() }
        }
    }
}
