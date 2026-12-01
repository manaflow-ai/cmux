import Foundation

/// The JSON lines `cmux-tui remote connect --headless --json` prints on stdout (moved here from the
/// Cloud module when Cloud machines were removed; SSH machine links still read them).
enum RemoteLinkEvent: Equatable, Sendable {
    /// The first `{"event":"connection-snapshot","local_socket":…}` names the local v12 socket the
    /// app connects to like a local daemon.
    case connected(localSocket: String)
    case other

    static func parse(_ line: String) -> RemoteLinkEvent {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["event"] as? String == "connection-snapshot",
              let socket = object["local_socket"] as? String, !socket.isEmpty else { return .other }
        return .connected(localSocket: socket)
    }

    /// A later `connection-snapshot` of a running link: whether its `connection.state` is
    /// `connected` (false while it redials, after it gave up or closed); nil for any other line.
    static func linkConnected(_ line: String) -> Bool? {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["event"] as? String == "connection-snapshot",
              let state = (object["connection"] as? [String: Any])?["state"] as? String else { return nil }
        return state == "connected"
    }
}
