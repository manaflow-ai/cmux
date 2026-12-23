public import Foundation

/// A photo or screenshot in the phone's library, as far as the "Send photo?" chip needs to know it.
public struct RecentPhoto: Sendable, Equatable, Identifiable {
    /// The photo library's local identifier: it names the photo on this phone only.
    public let id: String
    public let createdAt: Date
    public let isScreenshot: Bool

    public init(id: String, createdAt: Date, isScreenshot: Bool) {
        self.id = id
        self.createdAt = createdAt
        self.isScreenshot = isScreenshot
    }
}

/// When a composer offers the newest photo (Aziz, 2026-12-23, after WhatsApp's "Send photo?" chip):
/// just taken, and never offered before.
public struct RecentPhotoPolicy: Sendable {
    /// How long after it was taken a photo is offered.
    public static let window: TimeInterval = 120
    /// A photo dated slightly ahead of the phone's clock (another device's, synced) still counts as
    /// just taken; one further ahead has a wrong date and is not offered.
    static let futureTolerance: TimeInterval = 5

    public init() {}

    /// The oldest creation date worth asking the library for.
    public func cutoff(now: Date) -> Date { now.addingTimeInterval(-Self.window) }

    public func isFresh(_ photo: RecentPhoto, now: Date) -> Bool {
        let age = now.timeIntervalSince(photo.createdAt)
        return age >= -Self.futureTolerance && age < Self.window
    }

    /// How long `photo` can still be offered.
    public func remaining(_ photo: RecentPhoto, now: Date) -> TimeInterval {
        max(0, Self.window - now.timeIntervalSince(photo.createdAt))
    }

    /// The photo to offer, given the library's newest. Only the newest is ever considered: one the
    /// person passed on does not uncover the photo before it.
    public func suggestion(newest: RecentPhoto?, now: Date, ledger: RecentPhotoLedger) -> RecentPhoto? {
        guard let newest, isFresh(newest, now: now), !ledger.contains(newest.id) else { return nil }
        return newest
    }
}

/// The photos already offered, by local identifier, so each is offered once, across launches too.
/// Kept in the app's own defaults on this phone; nothing here is sent anywhere.
public struct RecentPhotoLedger {
    static let key = "recentPhoto.offeredIDs"
    /// A photo is only offered while it is minutes old, so a short memory is enough.
    static let limit = 32

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var ids: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    public func contains(_ id: String) -> Bool { ids.contains(id) }

    public func remember(_ id: String) {
        var ids = ids
        guard !ids.contains(id) else { return }
        ids.append(id)
        defaults.set(Array(ids.suffix(Self.limit)), forKey: Self.key)
    }
}
