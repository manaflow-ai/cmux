import CmuxNextDaemon
import Foundation

extension NotificationCenterService {
    /// Pastes `text` into `located`'s terminal, then Return as its own key, on the tab's own machine (a
    /// Cloud terminal's input goes over its link): a reply answered the tab, so it is read. False for a non-terminal.
    @discardableResult
    func type(_ text: String, into located: LocatedTab) -> Bool {
        guard let services, !text.isEmpty, located.tab.kind == .pty else { return false }
        let target = located.tab.surface
        services.daemon(for: located.pane).send("notification-reply") { connection in
            try await connection.send(target, text: text, paste: true)
            try await connection.send(target, text: "\r")
        }
        note("reply \(located.tab.id)")
        acknowledge(located.tab)
        return true
    }
}
