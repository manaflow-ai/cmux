import Foundation

/// The JSON lines cmux-tui helpers print on stdout.
package enum CloudLinkEvent: Equatable, Sendable {
    /// `wg hub`: `{"event":"hub-ready","socket":…,"routes":[…]}`.
    case hubReady(socket: String)
    /// `remote connect --headless --json`: the first
    /// `{"event":"connection-snapshot","local_socket":…}` names the local v12
    /// socket the app connects to like a local daemon.
    case connected(localSocket: String)
    /// `remote connect --headless --json`:
    /// `{"event":"session-renewed","local_socket":…,"previous_session":…,"session":…,"route":…}`. The daemon lost
    /// the link's last session (a cut longer than its resume lease, a daemon restart or update) and the link
    /// opened a new one on the same local socket: the same terminals, which the app attaches again. The
    /// `connection-snapshot` after it starts again at `connection.generation` 0.
    case sessionRenewed(localSocket: String)
    case other

    package static func parse(_ line: String) -> CloudLinkEvent {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = object["event"] as? String else { return .other }
        switch event {
        case "hub-ready":
            guard let socket = object["socket"] as? String, !socket.isEmpty else { return .other }
            return .hubReady(socket: socket)
        case "connection-snapshot":
            guard let socket = object["local_socket"] as? String, !socket.isEmpty else { return .other }
            return .connected(localSocket: socket)
        case "session-renewed":
            guard let socket = object["local_socket"] as? String, !socket.isEmpty else { return .other }
            return .sessionRenewed(localSocket: socket)
        default:
            return .other
        }
    }

    /// A later `connection-snapshot` of a running link: whether its
    /// `connection.state` is `connected` (false while it redials, after it
    /// gave up or closed); nil for any other line.
    package static func linkConnected(_ line: String) -> Bool? {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["event"] as? String == "connection-snapshot",
              let state = (object["connection"] as? [String: Any])?["state"] as? String else { return nil }
        return state == "connected"
    }
}
