import CmuxNextDaemon
import CmuxNextNotifications
import Foundation

/// A helper app's notification (PROTOCOL.md, "Notifications and badges"): a daemon notification on the helper's tab, as
/// `cmux notify` posts one, so it marks the tab unread, lists in the notifications and shows as a banner as the
/// person's notification settings say; a click shows the tab (`open(surface:)`). The body starts with the helper's
/// name, as a web notification's starts with its site. The session posts nothing from a build in Preview: this is
/// reached only for a helper the person approved. No rate limit: an approved helper is the person's own app.
extension NotificationCenterService {
    /// Posts tab `key`'s helper's notification on the daemon that holds the tab; an app-only tab (no daemon tab) gets
    /// one on this Mac's daemon with no tab.
    func postHelperNotification(key: String, name: String, title: String, body: String) {
        guard let services else { return }
        let pane = services.paneController(showingTab: key)
        let tab = pane.flatMap { pane in services.pages.stripID(showing: key, in: pane).flatMap(pane.tab) }
        let daemon = pane?.daemon ?? services.daemon
        let note = Self.helperNotification(name: name, title: title, body: body)
        let surface = tab?.surface
        daemon.send("helper notification") { connection in
            _ = try await connection.notify(title: note.title, body: note.body, surface: surface, source: NotificationSource.cli.rawValue)
        }
    }

    /// The notification's title and body: the helper's title (its name when it gave none), and its name above its body.
    nonisolated static func helperNotification(name: String, title: String, body: String) -> (title: String, body: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return (title.isEmpty ? name : title, body.isEmpty ? name : "\(name)\n\(body)")
    }
}
