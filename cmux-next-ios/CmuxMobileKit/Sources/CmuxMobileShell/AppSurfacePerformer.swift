#if os(iOS)
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileSurfaces
import Foundation
import OSLog
import UserNotifications

private let log = Logger(subsystem: "dev.cmux.mobile", category: "live-activity")

/// The app's `SurfaceActionPerformer`: what a Live Activity's buttons and taps (and any other
/// glanceable surface) do, with the code a notification button or a tapped link uses.
///
/// An answer (Allow, Deny, an option, a reply) is built only from the ask's delivered
/// notification, read through the push trust gate, never from the activity's own state (which
/// the service writes): `PushReplies.liveActivityOutcome`. Without such a notification (cleared,
/// sealed and never opened, untrusted) the app opens on the ask instead.
public final class AppSurfacePerformer: SurfaceActionPerformer, Sendable {
    public init() {}

    /// Sets the app's performer (the composition root, at launch).
    @MainActor
    public static func install() {
        SurfaceActions.performer = AppSurfacePerformer()
    }

    public func perform(_ action: SurfaceAction) async -> SurfaceActionResult {
        await Self.perform(action)
    }

    @MainActor
    static func perform(_ action: SurfaceAction) async -> SurfaceActionResult {
        log.info("surface action: \(action.logName, privacy: .public)")
        switch action {
        case .open(let route):
            open(route)
            return .opened
        case .messageChief(let thread, _, _, _):
            // Chief's composer, in the app: no surface sends to Chief yet.
            open(.chief(threadID: thread))
            return .opened
        case .allow(let eventID, _), .deny(let eventID), .answer(let eventID, _), .reply(let eventID, _, _):
            guard let button = PushReplies.liveActivityButton(action) else {
                open(.ask(eventID: eventID))
                return .opened
            }
            guard let notification = await delivered(eventID: eventID) else {
                log.info("surface action: no delivered notification for the ask; opening the app")
                open(.ask(eventID: eventID))
                return .opened
            }
            let content = notification.request.content
            let response = PushReplies.Response(
                actionIdentifier: button.identifier, text: button.text, userInfo: content.userInfo, fromPush: true, retries: nil,
                shown: PushTrustGate.Shown(title: content.title, subtitle: content.subtitle, body: content.body,
                                           category: content.categoryIdentifier))
            switch PushReplies.liveActivityOutcome(response) {
            case .send(let reply):
                guard let payload = response.payload else { return .opened }
                MacActivityController.shared.answered(eventID: eventID)
                let sent = await PushReplies.shared.handleFromLiveActivity(reply, open: payload)
                return sent ? .sent : .opened
            case .open(let payload):
                if let payload { NotificationRouter.shared.open(payload) } else { open(.ask(eventID: eventID)) }
                return .opened
            }
        }
    }

    /// The delivered notification of the ask `eventID` (its plain or sealed push).
    @MainActor
    static func delivered(eventID: String) async -> UNNotification? {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        return delivered.first { Self.eventID(of: $0.request.content.userInfo) == eventID }
    }

    /// The event id a notification's `userInfo` names: its payload's, or its sealed box's.
    static func eventID(of userInfo: [AnyHashable: Any]) -> String? {
        if let id = PushPayload(userInfo: userInfo)?.eventId { return id }
        if let id = SealedPush(userInfo: userInfo)?.eventId { return id }
        return (userInfo[PushTrustGate.sealedKey] as? [String: Any])?["eventId"] as? String
    }

    // MARK: Opening

    /// Opens the app on `route` (a widget's link, a button that needs the app).
    @MainActor
    static func open(_ route: SurfaceRoute) {
        guard let target = notificationRoute(route, asks: MacActivityController.shared.lastAsks, workspaces: workspaces()) else {
            return
        }
        NotificationRouter.shared.set(target)
    }

    /// The app's workspaces now (`RootView` sets the reader).
    @MainActor static var workspaces: () -> [Workspace] = { [] }

    /// Where `route` lands, as a tapped notification would (pure, tested). Nil: the app opens as it was.
    static func notificationRoute(_ route: SurfaceRoute, asks: [String: SurfaceAsk], workspaces: [Workspace]) -> NotificationRoute? {
        switch route {
        case .home:
            return nil
        case .chief(let thread):
            return NotificationRoute(kind: "chief", conversationID: thread)
        case .agent(let mac, let session):
            if session == SurfaceSnapshotBuilder.chiefSession { return NotificationRoute(kind: "chief", mac: storeMacID(mac, workspaces)) }
            return tabRoute(kind: "completed", mac: mac, tab: session, workspaces: workspaces)
        case .ask(let eventID):
            guard let ask = asks[eventID] else {
                // Not in the app's newest snapshot: the Feed, where every ask is.
                return NotificationRoute(kind: "question")
            }
            guard let tab = ask.sessionID else { return NotificationRoute(kind: ask.kind.rawValue, mac: storeMacID(ask.macID, workspaces)) }
            return tabRoute(kind: ask.kind.rawValue, mac: ask.macID, tab: tab, workspaces: workspaces)
        }
    }

    /// A route to a tab (an agent's session in a snapshot is its tab's id).
    private static func tabRoute(kind: String, mac: String, tab: String, workspaces: [Workspace]) -> NotificationRoute {
        let workspace = workspaces.first { SurfaceSnapshotBuilder.macKey($0.macID) == mac && $0.tabStubs.contains { $0.id == tab } }
        return NotificationRoute(kind: kind, mac: workspace?.macID ?? storeMacID(mac, workspaces), workspaceID: workspace?.id, tabID: tab)
    }

    /// The store's spelling of a Mac a surface names in lowercase (`SurfaceSnapshotBuilder.macKey`).
    private static func storeMacID(_ mac: String, _ workspaces: [Workspace]) -> String {
        workspaces.first { SurfaceSnapshotBuilder.macKey($0.macID) == mac }?.macID ?? mac
    }
}
#endif
