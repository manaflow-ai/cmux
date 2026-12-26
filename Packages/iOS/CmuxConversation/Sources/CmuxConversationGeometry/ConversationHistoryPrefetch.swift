#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// When the transcript reads older history ahead of the reader, and when that page lands.
///
/// Messages reads history from the device's database, so its 50-message
/// page (`CKUIBehavior.defaultConversationLoadMoreCount`) is there at once.
/// Ours may come over the network: about a second per page (the conversation
/// simulator's history latency, median 1.1 s), during which a fling covers
/// several screens. Asked for at 1.5 screens from the top, a hard fling
/// reached the top of what was loaded and bounced there until the page
/// came. The page is read four screens ahead.
///
/// It lands later, once the reader is within ``landWithin`` points of the top. A page that
/// landed four screens ahead made the content taller while the reader was still three quarters
/// of the way up what was loaded, and the scroll indicator jumped down there (Aziz,
/// 2026-12-12). Read ahead and held (`ConversationStore.prefetchOlder`), it lands with no
/// wait, so the distance only has to cover measuring its rows.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationHistoryPrefetch {
    public enum Decision: Equatable, Sendable {
        /// Land the page above (coalesced while one is on its way).
        case load
        /// Read the page above and hold it: nothing on screen changes.
        case prefetch
        /// The reader went back down: a failed request stops retrying.
        case stop
        case none
    }

    /// Screens from the top within which the page above is read ahead.
    public static let loadWithin: CGFloat = 4
    /// Points from the top within which the page above lands.
    public static let landWithin: CGFloat = 800
    /// Screens from the top beyond which it is no longer wanted.
    public static let stopBeyond: CGFloat = 6

    /// `distanceFromTop`: the current offset, or a fling's resting offset,
    /// from the top of the loaded transcript.
    public static func decision(distanceFromTop: CGFloat, viewport: CGFloat) -> Decision {
        let ahead = viewport * loadWithin
        if distanceFromTop < min(landWithin, ahead) { return .load }
        if distanceFromTop < ahead { return .prefetch }
        if distanceFromTop > viewport * stopBeyond { return .stop }
        return .none
    }

    /// Whether a page on the far side of `distance` is wanted at once: the page below a window
    /// that is away from the newest messages, which is read from the device and has no page
    /// read ahead.
    public static func wantsPage(distance: CGFloat, viewport: CGFloat) -> Bool {
        distance < viewport * loadWithin
    }
}
