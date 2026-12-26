import Foundation
import Testing
@testable import CmuxMobileSupport
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// "Send photo?" (Aziz, 2026-12-23): the photo just taken is offered once, for two minutes, and nothing
/// is read from it before a tap.
@MainActor
@Suite struct RecentPhotoTests {
    nonisolated static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func ledger() -> RecentPhotoLedger {
        RecentPhotoLedger(defaults: UserDefaults(suiteName: "recent-photo-\(UUID().uuidString)")!)
    }

    static func photo(_ id: String, age: TimeInterval = 0, screenshot: Bool = false) -> RecentPhoto {
        RecentPhoto(id: id, createdAt: start.addingTimeInterval(-age), isScreenshot: screenshot)
    }

    // MARK: Policy

    @Test(arguments: [(0.0, true), (119, true), (120, false), (3600, false), (-4, true), (-60, false)])
    func aPhotoIsOfferedForTwoMinutes(age: Double, offered: Bool) {
        let photo = Self.photo("a", age: age)
        #expect((RecentPhotoPolicy().suggestion(newest: photo, now: Self.start, ledger: Self.ledger()) != nil) == offered)
    }

    @Test func aPhotoIsOfferedOnceAcrossLaunches() {
        let name = "recent-photo-\(UUID().uuidString)"
        RecentPhotoLedger(defaults: UserDefaults(suiteName: name)!).remember("a")
        let relaunched = RecentPhotoLedger(defaults: UserDefaults(suiteName: name)!)
        let policy = RecentPhotoPolicy()
        #expect(policy.suggestion(newest: Self.photo("a"), now: Self.start, ledger: relaunched) == nil)
        #expect(policy.suggestion(newest: Self.photo("b"), now: Self.start, ledger: relaunched)?.id == "b")
    }

    @Test func theLedgerKeepsTheNewestIDsOnly() {
        let ledger = Self.ledger()
        for index in 0..<(RecentPhotoLedger.limit + 3) { ledger.remember("\(index)") }
        ledger.remember("5")
        #expect(ledger.ids.count == RecentPhotoLedger.limit)
        #expect(!ledger.contains("2"))
        #expect(ledger.contains("3"))
        #expect(ledger.ids.last == "\(RecentPhotoLedger.limit + 2)")
    }

    // MARK: Monitor

    final class Library: RecentPhotoLibrary, @unchecked Sendable {
        private let lock = NSLock()
        private var held: RecentPhoto?
        private var continuation: AsyncStream<Void>.Continuation?
        private var counts = (looks: 0, reads: 0, ended: false)

        var looks: Int { lock.withLock { counts.looks } }
        var reads: Int { lock.withLock { counts.reads } }
        var ended: Bool { lock.withLock { counts.ended } }

        init(_ photo: RecentPhoto?) { held = photo }

        func set(_ photo: RecentPhoto?) {
            lock.withLock { held = photo; return continuation }?.yield()
        }

        func newest(since date: Date) async -> RecentPhoto? {
            lock.withLock {
                counts.looks += 1
                return held.flatMap { $0.createdAt > date ? $0 : nil }
            }
        }

        func thumbnail(for id: String) async -> RecentPhotoThumbnail? {
            #if canImport(CoreGraphics)
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            return context?.makeImage().map(RecentPhotoThumbnail.init(image:))
            #else
            return RecentPhotoThumbnail()
            #endif
        }

        func imageData(for id: String) async -> Data? {
            lock.withLock { counts.reads += 1 }
            return Data(id.utf8)
        }

        func changes() -> AsyncStream<Void> {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.counts.ended = true }
            }
            lock.withLock { self.continuation = continuation }
            return stream
        }
    }

    final class Time { var now = RecentPhotoTests.start }

    func settle(_ done: () -> Bool) async {
        for _ in 0..<2000 where !done() { try? await Task.sleep(for: .milliseconds(1)) }
    }

    @Test func aPhotoIsOfferedAndReadOnlyOnATap() async {
        let library = Library(Self.photo("a", screenshot: true))
        let monitor = RecentPhotoMonitor(library: library, ledger: Self.ledger(), now: { Self.start })
        let token = monitor.begin()
        await settle { monitor.suggestion != nil }
        #expect(monitor.suggestion?.photo.id == "a")
        #expect(library.reads == 0)
        let taken = monitor.take()
        #expect(taken?.id == "a")
        #expect(monitor.suggestion == nil)
        if let taken { #expect(await monitor.imageData(for: taken) == Data("a".utf8)) }
        #expect(library.reads == 1)
        #expect(monitor.take() == nil, "a second tap attaches nothing")
        monitor.end(token)
    }

    @Test func aDismissedPhotoStaysAwayAndTheNextOneShows() async {
        let library = Library(Self.photo("a"))
        let monitor = RecentPhotoMonitor(library: library, ledger: Self.ledger(), now: { Self.start })
        let token = monitor.begin()
        await settle { monitor.suggestion != nil }
        monitor.dismiss()
        let looks = library.looks
        library.set(Self.photo("a"))
        await settle { library.looks > looks }
        #expect(monitor.suggestion == nil)
        library.set(Self.photo("b"))
        await settle { monitor.suggestion != nil }
        #expect(monitor.suggestion?.photo.id == "b")
        monitor.end(token)
    }

    @Test func aNewerPhotoReplacesTheOfferAndADeletedOneEndsIt() async {
        let library = Library(Self.photo("a"))
        let monitor = RecentPhotoMonitor(library: library, ledger: Self.ledger(), now: { Self.start })
        let token = monitor.begin()
        await settle { monitor.suggestion != nil }
        library.set(Self.photo("b"))
        await settle { monitor.suggestion?.photo.id == "b" }
        #expect(monitor.suggestion?.photo.id == "b")
        library.set(nil)
        await settle { monitor.suggestion == nil }
        #expect(monitor.suggestion == nil)
        monitor.end(token)
    }

    @Test func anOfferExpiresByItself() async {
        let library = Library(Self.photo("a", age: RecentPhotoPolicy.window - 0.1))
        let monitor = RecentPhotoMonitor(library: library, ledger: Self.ledger(), now: { Self.start })
        let token = monitor.begin()
        await settle { monitor.suggestion != nil }
        #expect(monitor.suggestion != nil)
        await settle { monitor.suggestion == nil }
        #expect(monitor.suggestion == nil)
        monitor.end(token)
    }

    /// The clock moved on while the app was away: the next look takes the old offer down.
    @Test func anOfferOutOfDateOnReturnGoes() async {
        let time = Time()
        let library = Library(Self.photo("a"))
        let monitor = RecentPhotoMonitor(library: library, ledger: Self.ledger(), now: { time.now })
        let token = monitor.begin()
        await settle { monitor.suggestion != nil }
        time.now = Self.start.addingTimeInterval(RecentPhotoPolicy.window + 1)
        library.set(Self.photo("a"))
        await settle { monitor.suggestion == nil }
        #expect(monitor.suggestion == nil)
        monitor.end(token)
    }

    @Test func theOfferCarriesOverToTheNextComposerAndEndsWithTheLast() async {
        let library = Library(Self.photo("a"))
        let ledger = Self.ledger()
        let monitor = RecentPhotoMonitor(library: library, ledger: ledger, now: { Self.start })
        let chief = monitor.begin()
        await settle { monitor.suggestion != nil }
        let agent = monitor.begin()
        monitor.end(chief)
        #expect(monitor.suggestion?.photo.id == "a")
        #expect(!library.ended)
        monitor.end(agent)
        #expect(monitor.suggestion == nil)
        await settle { library.ended }
        #expect(library.ended, "the library is watched with no composer on screen")
        // Offered once: a composer opened later does not offer it again.
        let looks = library.looks
        let later = monitor.begin()
        await settle { library.looks > looks }
        #expect(monitor.suggestion == nil)
        monitor.end(later)
    }

    @Test func withoutAccessNothingIsOffered() async {
        let library = Library(nil)
        let monitor = RecentPhotoMonitor(library: library, ledger: Self.ledger(), now: { Self.start })
        let token = monitor.begin()
        await settle { library.looks > 0 }
        #expect(monitor.suggestion == nil)
        monitor.end(token)
    }
}
