public import CmuxNextSettings
public import Foundation

/// What a chat on another machine shows, as app events on `events.stream` (`cmux events`), so a
/// probe reads the app's own word for it instead of walking the window's accessibility tree
/// (cmuxterm-hq remote_reconnect_probe.py: 63 reds in a row were a walk cut at 25 levels, not a
/// missing row). Two events, each with `at_ms`, this Mac's wall clock in ms since the epoch:
///
/// - `agent.peer.link` `{peer, state, at_ms}`: the app's acpmux pushed a peer's link state
///   (`_acpmux/peer_state_changed`: `connected` only after the handshake; `connecting`, `degraded`,
///   `reconnecting`, `restarting`, `offline`...). The composer's machine-link row draws this push
///   (peerLink.ts), so its states and their times are the row's.
/// - `agent.chat.live_paint` `{session, peer, link, at_ms}`: a chat of `peer` drew its live session: acpmux's
///   settled view of it, or the page's own attach to it answered (the page's `pane.painted` with `settled` or
///   `live`; the first one per chat a pane shows). A chat's first open has no settled view (acpmux writes one
///   for the next open, settled_attach.rs), so `live` is what a fresh chat reports. `link` is the peer's last
///   state pushed before it.
///
/// Nothing is drawn or changed for the person; a chat on this Mac publishes nothing. O(1) each.
/// The App owns one (``AgentPaneMachineLink/events``) and points `publish` at the control socket's bus.
public final class RemoteChatEvents {
    public static let linkEvent = "agent.peer.link"
    public static let livePaintEvent = "agent.chat.live_paint"

    /// Publishes one event (`name`, `payload`) on the control socket's bus, once it is up.
    public var publish: (_ name: String, _ payload: [String: JSONValue]) -> Void = { _, _ in }
    /// The acpmux peer a session runs on (its lane's `peer`), nil for a chat on this Mac.
    public var peerOf: (String) -> String? = { _ in nil }
    public var now: () -> Date = { Date() }

    /// Each peer's last pushed state, for the paint's `link`. Peers are few (enrolled machines).
    public private(set) var links: [String: String] = [:]

    /// Chats that drew live before the lane list named their machine, with the time they drew, newest last. A
    /// chat opened by `cmux agent open-tab` can paint before the app's lane list has it; the paint is published
    /// once its machine is known instead of being dropped (cmuxterm-hq goal remote-reconnect-fast: runs
    /// 46476199345 and 46559857108 read no paint within 15 s, while other runs read one in 0.7 to 2.2 s). A chat
    /// on this Mac never gets a machine, so only the last few are kept.
    private var waitingForPeer: [(session: String, atMs: JSONValue)] = []
    /// Chats published from ``waitingForPeer``: the pane's next paint of one of them records it without a second event.
    private var publishedWhileWaiting: Set<String> = []
    private static let waitingLimit = 8

    public init() {}

    public func linkChanged(peer: String?, state: String?) {
        guard let peer, !peer.isEmpty, let state, !state.isEmpty else { return }
        links[peer] = state
        publish(Self.linkEvent, ["peer": .string(peer), "state": .string(state), "at_ms": atMilliseconds])
        publishWaiting()
    }

    /// A pane drew `session` live (its settled view, or its attach answered); `last` is the session its previous paint published for. Publishes
    /// only the first settled paint of each chat a pane shows (the page reports one on every settled draw), so a
    /// probe timing from it never reads a repaint. Returns the session the pane remembers: still `last` while the
    /// chat's machine is unknown, so its next paint asks again.
    public func livePainted(session: String?, last: String?) -> String? {
        guard let session, session != last else { return last }
        if publishedWhileWaiting.remove(session) != nil { return session }
        guard let peer = peerOf(session), !peer.isEmpty else {
            if !waitingForPeer.contains(where: { $0.session == session }) {
                waitingForPeer.append((session, atMilliseconds))
                if waitingForPeer.count > Self.waitingLimit { waitingForPeer.removeFirst() }
            }
            return last
        }
        let waited = waitingForPeer.firstIndex { $0.session == session }.map { waitingForPeer.remove(at: $0).atMs }
        publishPaint(session: session, peer: peer, atMs: waited ?? atMilliseconds)
        return session
    }

    /// Publishes the paints of waiting chats whose machine the lane list now names, at the time they drew.
    public func publishWaiting() {
        guard !waitingForPeer.isEmpty else { return }
        waitingForPeer.removeAll { waiting in
            guard let peer = peerOf(waiting.session), !peer.isEmpty else { return false }
            publishPaint(session: waiting.session, peer: peer, atMs: waiting.atMs)
            publishedWhileWaiting.insert(waiting.session)
            return true
        }
    }

    private func publishPaint(session: String, peer: String, atMs: JSONValue) {
        publish(Self.livePaintEvent, [
            "session": .string(session), "peer": .string(peer),
            "link": links[peer].map(JSONValue.string) ?? .null, "at_ms": atMs,
        ])
    }

    private var atMilliseconds: JSONValue { .number((now().timeIntervalSince1970 * 1000).rounded()) }
}
