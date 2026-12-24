import Foundation
import CmuxRemoteLayerWire

extension RemoteLayerPaneSession {
    /// Sets ``badge`` (never below 0) and tells ``onBadge`` when it changed.
    func setBadge(_ count: Int) {
        let count = max(count, 0)
        guard count != badge else { return }
        badge = count
        onBadge?(count)
    }

    /// The helper posted a notification (``RemoteLayerMessage/notify(_:)``).
    func notified(_ note: RemoteLayerMessage.Notify) {
        // SECURITY: the person's approval of this build is what lets a helper speak in cmux's notifications, as it is
        // what lets their input reach it: a build in Preview (not approved yet) posts nothing. No rate limit: an
        // approved helper is the person's own app (PROTOCOL.md, "Notifications and badges").
        guard preview == nil else { return }
        onNotify?(note.title, note.body)
    }

    /// The helper asked to open a link (``RemoteLayerMessage/openLink(_:)``). Only a web link, opened as a link clicked in
    /// this pane opens; any other scheme is skipped.
    func openLink(_ link: RemoteLayerMessage.OpenLink) {
        // SECURITY: a build in Preview opens none, as with ``notified(_:)``. The person's clicks never reach it, so any
        // link it sends is its own doing.
        guard preview == nil, let url = link.webURL else { return }
        onOpenLink?(url, link.background ?? false, view)
    }
}
