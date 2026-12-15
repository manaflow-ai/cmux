import CmuxMobileTransport

/// Where a terminal's output channel opens (PROTOCOL.md "Lanes").
///
/// A terminal's session holds its channel only while the terminal is shown: it opens when the
/// tab comes on screen (or just ahead of it) and closes when the tab leaves. So the lane is
/// chosen once, when the channel opens, and never changes under a stream: no byte of output
/// can arrive twice or out of order for a move between lanes, because there is none.
///
/// That channel opens on the `chat` lane, the stream of the tab on screen: the terminal's output
/// then has the tab on screen's rank in the tunnel, ahead of a full read of the Workspaces list,
/// the other chats and files, like an open chat's words. There is no switch: a link or a Mac
/// without that lane opens an ordinary channel on the main stream itself. Keystrokes are on the
/// input lane either way.
enum TerminalOutputLane {
    static func open(on link: any MacLink, args: [String: String]) async throws -> any LinkChannel {
        try await link.openChatChannel(service: "daemon", args: args)
    }
}
