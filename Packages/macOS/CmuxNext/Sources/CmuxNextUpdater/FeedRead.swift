public import Foundation
public import CmuxUpdater

/// The feed's newest build for a ring, and when that was known (``UpdaterService/lastFeedRead``).
public struct FeedRead: Sendable, Equatable {
    /// The newest build the feed offers this Mac, or nil when it offers nothing newer than the running one.
    public let newest: String?
    public let at: Date
    public let ring: UpdateRing

    public init(newest: String?, at: Date, ring: UpdateRing) {
        self.newest = newest
        self.at = at
        self.ring = ring
    }

    init(_ result: UpdateProbeResult, at: Date, ring: UpdateRing) {
        if case .updateAvailable(let item) = result.outcome { newest = item.version } else { newest = nil }
        self.at = at
        self.ring = ring
    }
}
