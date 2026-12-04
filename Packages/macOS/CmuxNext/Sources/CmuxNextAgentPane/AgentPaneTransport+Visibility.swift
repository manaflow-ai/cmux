import Foundation

/// Sends lightweight `_acpmux/view` page-visibility notifications on a local pane socket so the
/// daemon stops pushing other chats' list notices while the pane is hidden/asleep and sends one
/// catch-up notice on show.
@MainActor
enum AcpmuxVisibilitySync {
    static func sync(remoteWire: Bool, sentFirst: Bool, socket: AcpmuxPaneSocket?,
                     asleep: Bool, lastNotified: inout Bool?) {
        guard !remoteWire, sentFirst, let socket, !socket.isClosed else { return }
        if lastNotified == nil && !asleep { return }
        guard lastNotified != asleep else { return }
        let frame = asleep
            ? #"{"jsonrpc":"2.0","method":"_acpmux/view","params":{"visible":false}}"#
            : #"{"jsonrpc":"2.0","method":"_acpmux/view","params":{"visible":true}}"#
        if socket.send(frame) == nil { lastNotified = asleep }
    }
}
