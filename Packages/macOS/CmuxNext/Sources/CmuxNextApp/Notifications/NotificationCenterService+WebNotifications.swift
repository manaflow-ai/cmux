import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextNotifications
import CmuxNextSettings
import Foundation

/// A page's web notification (`BrowserTabIntent.webNotification`): a daemon
/// notification on the page's tab, as `cmux notify` posts one, so it marks
/// the tab unread and follows the notification settings. The banner's body
/// starts with the page's site. A click focuses the tab (`open(surface:)`)
/// and runs the page's click handler.
extension NotificationCenterService {
    func postWebNotification(_ notification: BrowserWebNotification, surface: SurfaceID) {
        guard let services else { return }
        let title = notification.title
        let body = notification.body.isEmpty ? notification.site : "\(notification.site)\n\(notification.body)"
        let (clicks, click, pid) = (webNotificationClicks, notification.click, services.daemon.store.identity?.pid)
        services.daemon.send("web notification") { connection in
            let id = try await connection.notify(title: title, body: body, surface: surface, source: NotificationSource.cli.rawValue)
            await clicks.add(DesktopNotifier.tabBannerID(id.rawValue, daemonPID: pid), click)
        }
    }
}
