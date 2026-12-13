import Foundation

/// What a terminal's liveness check asks its link before it calls the attach channel stuck.
///
/// A ping on the attach channel that nobody answers within the check's timeout means the channel
/// is stuck only when the link under it carried traffic that whole time. It does not when:
///
/// - the ping spanned a link outage: its answer is late whatever the channel does. Reattaching on
///   it cost about a second of slow keys right after short outages (2026-12-13, real pair:
///   "attach channel silent" 0.4 to 0.9 s after 3 of 10 outages);
/// - the link is full: the ping waits on its stream behind an upload's bytes for longer than the
///   timeout. Each reattach then waits behind the same bytes, so a terminal open during a photo
///   upload reattached about every 25 s and the upload took four minutes (2026-12-13).
///
/// So the check asks the link itself to round-trip (`MacLink.ping`), after a second ping on the
/// channel. The link's ping leaves after the channel's on the same stream, so its pong coming
/// back first says the link carries traffic and the channel does not answer: stuck. The channel
/// answering first says it was slow, not stuck. Neither coming back is the link's own business:
/// its heartbeat proves or redials it.
public struct TerminalLinkCheck: Sendable {
    /// One round trip of the link's own ping; false when it fails or there is no link.
    public var pong: @Sendable () async -> Bool

    public init(pong: @escaping @Sendable () async -> Bool) {
        self.pong = pong
    }
}
