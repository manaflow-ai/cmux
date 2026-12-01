#if DEBUG
import CmuxMobileFeed
import Foundation

/// Screenshot rig (DEBUG only): `CMUX_MOBILE_FEED_LIVE_FIXTURE=1` filled the Feed from a fixed
/// Mac's agent chats. Agent chats are gone from this iPhone, so it fills nothing now; the
/// terminal agents' rig is `TerminalFeedFixture`. Kept so the app's launch call stays valid.
@MainActor
public final class LiveFeedFixture {
    public static let shared = LiveFeedFixture()

    public var isRequested: Bool { ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_LIVE_FIXTURE"] == "1" }

    /// Does nothing: there are no agent chats to fill the Feed from.
    public func startIfRequested(store: FeedStore = .shared) {}
}
#endif
