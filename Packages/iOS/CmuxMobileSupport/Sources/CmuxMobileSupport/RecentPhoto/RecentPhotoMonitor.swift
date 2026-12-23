public import Foundation
public import Observation
#if canImport(CoreGraphics)
public import CoreGraphics
#endif

/// A small picture of a photo, for the chip.
public struct RecentPhotoThumbnail: @unchecked Sendable {
    // CGImage is immutable, so it is safe to pass between threads.
    #if canImport(CoreGraphics)
    public let image: CGImage
    public init(image: CGImage) { self.image = image }
    #else
    public init() {}
    #endif
}

/// Where the monitor reads photos from: the phone's library (``SystemRecentPhotoLibrary``), or a test's.
/// No call here ever asks the person for access.
public protocol RecentPhotoLibrary: Sendable {
    /// The newest photo taken since `date` that the app may see; nil without access.
    func newest(since date: Date) async -> RecentPhoto?
    func thumbnail(for id: String) async -> RecentPhotoThumbnail?
    /// The photo's own bytes, read only once the person taps the chip.
    func imageData(for id: String) async -> Data?
    /// Yields when there may be a newer photo: a screenshot was taken, the library changed, or the
    /// app came back to the front.
    func changes() -> AsyncStream<Void>
}

/// The photo the composers offer right now ("Send photo?"), shared by all of them.
///
/// It looks at the library only while a composer is on screen (``begin()`` to ``end(_:)``). A photo is
/// offered once: showing it records it (``RecentPhotoLedger``), and it leaves when it is attached,
/// dismissed or ``RecentPhotoPolicy/window`` old, or when the last composer goes. One monitor for all
/// composers, because several can be mounted at once (a workspace keeps its neighbor tabs' pages): they
/// show the same offer, a dismissal in one clears it in all, and it carries over when one composer's
/// screen is pushed over another's.
@MainActor
@Observable
public final class RecentPhotoMonitor {
    public struct Suggestion: Equatable, Sendable {
        public let photo: RecentPhoto
        public let thumbnail: RecentPhotoThumbnail
        public static func == (lhs: Suggestion, rhs: Suggestion) -> Bool { lhs.photo == rhs.photo }
    }

    public private(set) var suggestion: Suggestion?

    @ObservationIgnored private let library: any RecentPhotoLibrary
    @ObservationIgnored private let ledger: RecentPhotoLedger
    @ObservationIgnored private let policy = RecentPhotoPolicy()
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var composers: Set<UUID> = []
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    public init(library: any RecentPhotoLibrary, ledger: RecentPhotoLedger = RecentPhotoLedger(),
                clock: any Clock<Duration> = ContinuousClock(), now: @escaping @MainActor () -> Date = { Date() }) {
        self.library = library
        self.ledger = ledger
        self.clock = clock
        self.now = now
    }

    /// A composer came on screen. Hand the token to ``end(_:)`` when it leaves.
    public func begin() -> UUID {
        let token = UUID()
        composers.insert(token)
        if watching == nil {
            let changes = library.changes()
            watching = Task { [weak self] in
                await self?.refresh()
                for await _ in changes {
                    guard let self, !Task.isCancelled else { return }
                    await self.refresh()
                }
            }
        }
        return token
    }

    public func end(_ token: UUID) {
        composers.remove(token)
        guard composers.isEmpty else { return }
        watching?.cancel()
        watching = nil
        clear()
    }

    /// The person closed the chip.
    public func dismiss() { clear() }

    /// The person tapped the chip: the offer goes and its photo is theirs to attach
    /// (``imageData(for:)``).
    public func take() -> RecentPhoto? {
        defer { clear() }
        return suggestion?.photo
    }

    public func imageData(for photo: RecentPhoto) async -> Data? { await library.imageData(for: photo.id) }

    private func refresh() async {
        let newest = await library.newest(since: policy.cutoff(now: now()))
        guard !Task.isCancelled else { return }
        if let shown = suggestion {
            if shown.photo.id == newest?.id, policy.isFresh(shown.photo, now: now()) { return }
            // Deleted, expired while the app was away, or no longer the newest.
            clear()
        }
        guard let photo = policy.suggestion(newest: newest, now: now(), ledger: ledger),
              let thumbnail = await library.thumbnail(for: photo.id), !Task.isCancelled,
              policy.isFresh(photo, now: now()) else { return }
        ledger.remember(photo.id)
        suggestion = Suggestion(photo: photo, thumbnail: thumbnail)
        let left = policy.remaining(photo, now: now())
        expiry = Task { [weak self, clock] in
            try? await clock.sleep(for: .seconds(left))
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    private func clear() {
        expiry?.cancel()
        expiry = nil
        if suggestion != nil { suggestion = nil }
    }
}
