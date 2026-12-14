import CmuxMobileTransport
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
/// So the check pings a second channel, opened the way the attach channel was, after a second
/// ping on the attach channel itself. Both pings are the same class of data on the same stream
/// of the link: whatever holds one back holds the other back, and the attach channel's left
/// first. The second channel answering first says the link carries the terminal's data and the
/// attach channel does not answer: stuck. The attach channel answering first says it was slow,
/// not stuck. Neither coming back is the link's own business: its heartbeat proves or redials it.
///
/// The link's own ping (`MacLink.ping`) cannot stand in for the second channel: it is a control
/// frame, which the link's writer sends before any channel's data. With an upload filling the
/// link it came back in one round trip while the attach channel's ping waited behind the upload,
/// so the terminal still reattached (bench, 2026-12-13: 5 reattaches during one slow upload).
public struct TerminalLinkCheck: Sendable {
    /// One round trip on the link in the terminal's class of data; false when it fails or there
    /// is no link.
    public var pong: @Sendable () async -> Bool

    public init(pong: @escaping @Sendable () async -> Bool) {
        self.pong = pong
    }

    /// A check that opens one more channel with `open` (what the terminal's attach channel is
    /// opened with), pings on it for at most `wait`, and closes it.
    public static func secondChannel(
        wait: Duration = .seconds(6), open: @escaping @Sendable () async throws -> DaemonClient
    ) -> TerminalLinkCheck {
        TerminalLinkCheck {
            guard let client = try? await open() else { return false }
            let answered = (try? await client.request("ping", deadline: wait)) != nil
            await client.close()
            return answered
        }
    }
}
