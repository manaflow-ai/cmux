import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// Reading a kept file never waits for another file being kept. Aziz, 2026-12-14, on his iPhone:
/// "In this video I Still experience hitches": while he flung into older messages of his own
/// Chief for the first time, the display held 50 to 67 ms about every 0.3 s. Each page of older
/// messages asks this store, on the main thread, for the pictures the phone holds
/// (`ConversationStore.keptAttachmentData`), while each picture just read from the Mac is being
/// kept here from another thread: its bytes written, then every kept file counted
/// (`PreviewCopyCache.trim`), all inside the one lock a read takes.
@Suite(.serialized) struct KeptCopiesReadWaitTests {
    private static func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("kept-read-wait-\(UUID().uuidString)", isDirectory: true)
    }

    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isRight: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// Runs `read` on another thread; whether it ended within `seconds` with the right answer.
    private func ends(within seconds: Double, _ read: @escaping @Sendable () -> Bool) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        Thread.detachNewThread {
            answer.isRight = read()
            done.signal()
        }
        return done.wait(timeout: .now() + seconds) == .success && answer.isRight
    }

    @Test(.timeLimit(.minutes(3))) func aReadDoesNotWaitForAnotherFilesBytesToBeWritten() throws {
        let cache = PreviewCopyCache(root: Self.root())
        defer { cache.clear() }
        cache.keep(scope: "s", path: "shown", tag: "t1", data: Data(repeating: 7, count: 4096))
        let writing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), kept = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            // A large picture on a slow disk: its write is held until the read below has ended.
            cache.keep(scope: "s", path: "arriving", size: 3, tag: "t2") { file in
                writing.signal()
                release.wait()
                try Data([1, 2, 3]).write(to: file)
            }
            kept.signal()
        }
        writing.wait()
        let read = ends(within: 5) { cache.kept(scope: "s", path: "shown").flatMap { cache.data(of: $0) }?.count == 4096 }
        // A file not kept is answered at once too.
        let missed = ends(within: 5) { cache.kept(scope: "s", path: "never") == nil }
        release.signal()
        kept.wait()
        #expect(read, "reading a kept file waited for another file's bytes to be written")
        #expect(missed, "asking for a file that is not kept waited for another file's bytes to be written")
        // The held write did land, whole.
        #expect(cache.kept(scope: "s", path: "arriving").flatMap { cache.data(of: $0) } == Data([1, 2, 3]))
    }

    @Test(.timeLimit(.minutes(3))) func aReadDoesNotWaitWhileTheKeptFilesAreCounted() throws {
        let cache = PreviewCopyCache(root: Self.root())
        defer { cache.clear() }
        cache.keep(scope: "s", path: "shown", tag: "t1", data: Data(repeating: 7, count: 4096))
        let counting = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), kept = DispatchSemaphore(value: 0)
        cache.willTrim = {
            counting.signal()
            release.wait()
        }
        Thread.detachNewThread {
            cache.keep(scope: "s", path: "arriving", tag: "t2", data: Data([1, 2, 3]))
            kept.signal()
        }
        counting.wait()
        let read = ends(within: 5) { cache.kept(scope: "s", path: "shown").flatMap { cache.data(of: $0) }?.count == 4096 }
        // The file whose keeping is still counting the others is there to read already.
        let arrived = ends(within: 5) { cache.kept(scope: "s", path: "arriving").flatMap { cache.data(of: $0) } == Data([1, 2, 3]) }
        release.signal()
        kept.wait()
        cache.willTrim = nil
        #expect(read, "reading a kept file waited for the count of every kept file")
        #expect(arrived, "a file just kept could not be read until every kept file was counted")
    }

    /// What a page's reads cost and how long they wait, with as many kept files as a long
    /// conversation leaves: numbers for the pull request, and a bound loose enough for any host.
    @Test(.timeLimit(.minutes(4)), arguments: [500, 3_000]) func whatAPagesReadsWait(files: Int) throws {
        let root = Self.root()
        let cache = PreviewCopyCache(root: root)
        let copies = KeptAttachmentCopies(cache: cache)
        defer { cache.clear() }
        // Kept files from earlier (posters, mostly): what a count has to go through.
        for index in 0..<files {
            let folder = root.appendingPathComponent("filler-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 2048).write(to: folder.appendingPathComponent("data"))
        }
        @Sendable func hash(_ name: String) -> String { SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() }
        let held = (0..<5).map { hash("held-\($0)") }, absent = (0..<5).map { hash("absent-\($0)") }
        for name in held { copies.keep(Data(repeating: 9, count: 300_000), scope: "s", hash: name) }

        let clock = ContinuousClock()
        @Sendable func ms(_ duration: Duration) -> Double {
            (Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 * 100).rounded() / 100
        }
        /// One page's ten lookups (five pictures the phone holds, five it does not): how long.
        var wrong = 0
        func page() -> Double {
            let start = clock.now
            for name in held where copies.data(scope: "s", hash: name)?.count != 300_000 { wrong += 1 }
            for name in absent where copies.data(scope: "s", hash: name) != nil { wrong += 1 }
            return ms(clock.now - start)
        }
        // Alone.
        let alone = (0..<200).map { _ in page() }.sorted()

        // While pictures read from the Mac are kept, one after the other, from another thread.
        let stop = NSLock()
        nonisolated(unsafe) var stopped = false
        nonisolated(unsafe) var keeps: [Double] = []
        let ended = DispatchSemaphore(value: 0)
        let picture = Data(repeating: 5, count: 3_000_000)
        Thread.detachNewThread {
            var index = 0
            while !stop.withLock({ stopped }) {
                let start = clock.now
                copies.keep(picture, scope: "s", hash: hash("arriving-\(index % 12)"))
                let took = ms(clock.now - start)
                stop.withLock { keeps.append(took) }
                index += 1
                usleep(2_000)
            }
            ended.signal()
        }
        var beside: [Double] = []
        let until = clock.now + .seconds(4)
        while clock.now < until {
            beside.append(page())
            usleep(1_000)
        }
        stop.withLock { stopped = true }
        ended.wait()
        beside.sort()
        let keepTimes = stop.withLock { keeps }.sorted()

        struct Result: Encodable {
            var keptFiles: Int
            var pageAloneMedianMs: Double
            var pageAloneMaxMs: Double
            var pageBesideKeepsMedianMs: Double
            var pageBesideKeepsP95Ms: Double
            var pageBesideKeepsMaxMs: Double
            var pagesOver8Ms: Int
            var pages: Int
            var keepMedianMs: Double
            var keepMaxMs: Double
            var keeps: Int
        }
        let result = Result(
            keptFiles: files, pageAloneMedianMs: alone[alone.count / 2], pageAloneMaxMs: alone.last ?? 0,
            pageBesideKeepsMedianMs: beside[beside.count / 2], pageBesideKeepsP95Ms: beside[beside.count * 95 / 100],
            pageBesideKeepsMaxMs: beside.last ?? 0, pagesOver8Ms: beside.count { $0 > 8.3 }, pages: beside.count,
            keepMedianMs: keepTimes.isEmpty ? 0 : keepTimes[keepTimes.count / 2], keepMaxMs: keepTimes.last ?? 0, keeps: keepTimes.count
        )
        let line = String(decoding: (try? JSONEncoder().encode(result)) ?? Data(), as: UTF8.self)
        print("KEPT_READ_WAIT \(line)")
        Attachment.record(line, named: "kept-read-wait-\(files).json")
        #expect(keepTimes.count >= 3)
        #expect(wrong == 0, "\(wrong) reads gave the wrong bytes or bytes never kept")
        // A page's reads take their own time, not a keep's: beside the keeps nearly every page
        // takes less than half of what one keep does (it waited for whole keeps before).
        #expect(result.pageBesideKeepsP95Ms < max(2, result.keepMedianMs / 2),
                "a page's reads waited for files being kept: p95 \(result.pageBesideKeepsP95Ms) ms beside keeps of \(result.keepMedianMs) ms")
    }
}
