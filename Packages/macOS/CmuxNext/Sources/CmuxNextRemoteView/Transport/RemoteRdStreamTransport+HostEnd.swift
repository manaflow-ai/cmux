import Foundation
import os

/// Which host answered a session and why it ended it. The host's `ended`/`refused` reason is the
/// session's end reason (`endReason`, read by `cmux app remote-views`): the stream closing right
/// after it only says how many bytes came, and a close after the handshake ended records nothing.
extension RemoteRdStreamTransport {
    private static let hostLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-view-rd")

    /// Logs a host's welcome, ended or refused; returns the end reason an `ended` or `refused`
    /// gives the session, nil for any other message.
    static func noteHost(_ control: RemoteRdControl) -> String? {
        if case let .welcome(welcome) = control { logWelcome(welcome) }
        guard let line = hostEndReason(control) else { return nil }
        hostLogger.notice("\(line, privacy: .public)")
        return line
    }

    static func hostEndReason(_ control: RemoteRdControl) -> String? {
        switch control {
        case let .ended(reason): "rd host ended the session: \(reason)"
        case let .refused(reason): "rd host refused the session: \(reason)"
        default: nil
        }
    }

    /// The host's welcome: its encoder, picture size, carrier, service and caps.
    private static func logWelcome(_ welcome: RemoteRdWelcome) {
        let caps = (welcome.caps ?? []).joined(separator: ",")
        hostLogger.info(
            "rd host welcome: \(welcome.encoder, privacy: .public), \(welcome.width, privacy: .public)x\(welcome.height, privacy: .public), carrier \(welcome.carrier, privacy: .public), service \(welcome.service ?? "none", privacy: .public), caps \(caps, privacy: .public)"
        )
    }
}
