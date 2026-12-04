#if DEBUG && os(iOS) && targetEnvironment(simulator)
import CmuxMobileLive
import CmuxMobileNotifications
import Foundation
import OSLog
import UserNotifications

/// DEBUG, simulator only: `xcrun simctl push` never runs a Notification Service
/// Extension, so a sealed push (PR B) stays its generic banner there. With
/// `SIMCTL_CHILD_CMUX_MOBILE_DEV_SERVICE_PUSH=<file>` (an APNs body the real
/// Mac host and Worker produced), the app runs the extension's own code
/// (`ServicePush`) on it at launch and posts the result as a notification, so
/// the rig can exercise the opened banner, its buttons and their replies.
/// Release, Production and device builds compile none of it.
struct SimulatedServiceExtension {
    static let variable = "CMUX_MOBILE_DEV_SERVICE_PUSH"
    /// `SIMCTL_CHILD_CMUX_MOBILE_DEV_PUSH_TOKEN=1`: registers a stand-in APNs token (a
    /// simulator gets none), so the service records this phone's notification settings
    /// and the Mac learns which kinds it wants. Nothing is ever delivered to it.
    static let tokenVariable = "CMUX_MOBILE_DEV_PUSH_TOKEN"

    @MainActor static func registerStandInTokenIfAsked(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment[tokenVariable] == "1" else { return }
        PushRegistration.shared.didRegister(deviceToken: Data(repeating: 0xab, count: 32))
    }

    /// `SIMCTL_CHILD_CMUX_MOBILE_DEV_PUSH_ACCOUNT=<user id>`: the signed-in account the
    /// service extension reads (`PushActiveAccount`), which a mock sign-in never publishes, so
    /// a capture of a routable push shows what a signed-in phone shows instead of the
    /// withheld banner (`ServicePush.withheld`).
    static let accountVariable = "CMUX_MOBILE_DEV_PUSH_ACCOUNT"

    /// The value is a file path, or the APNs body itself (starting with `{`), or a JSON array
    /// of bodies posted oldest first, which a UI test can pass in its launch environment
    /// without sharing a file with the app.
    static func deliverIfAsked(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let value = environment[variable], !value.isEmpty,
              let data = value.hasPrefix("{") || value.hasPrefix("[") ? Data(value.utf8) : FileManager.default.contents(atPath: value)
        else { return }
        // `SIMCTL_CHILD_CMUX_MOBILE_DEV_PUSH_CLEAR=1`: Notification Center starts empty, so one capture's
        // pushes never sit among an earlier launch's.
        if environment["CMUX_MOBILE_DEV_PUSH_CLEAR"] == "1" {
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
        if let user = environment[accountVariable], !user.isEmpty, let account = PushActiveAccount.current() {
            try? account.update(userID: user)
        }
        let objects: [[String: Any]] = switch try? JSONSerialization.jsonObject(with: data) {
        case let list as [[String: Any]]: list
        case let one as [String: Any]: [one]
        default: []
        }
        // Each body as its JSON bytes: Sendable, so it crosses to the main queue below.
        let bodies: [Data] = objects.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
        // `SIMCTL_CHILD_CMUX_MOBILE_DEV_PUSH_DELAY=<seconds>` (at least 3): every push is scheduled
        // that long out, half a second apart, so a capture can lock the phone first and see them arrive
        // on the lock screen. The system delivers them; the app may be suspended by then.
        let delay = environment["CMUX_MOBILE_DEV_PUSH_DELAY"].flatMap(Double.init).flatMap { $0 >= 3 ? $0 : nil }
        // A fresh simulator was never asked: ask first (a no-op once answered), so the push shows.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
            if let delay {
                DispatchQueue.main.async {
                    for (index, body) in bodies.enumerated() { post(body, after: delay + 0.5 * Double(index)) }
                }
                return
            }
            // Oldest first, each a moment after the one before (in this process: a time-interval
            // trigger under a second never fired in a capture), so Notification Center keeps their order.
            for (index, body) in bodies.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 * Double(index)) { post(body) }
            }
        }
    }

    private static func post(_ json: Data, after delay: TimeInterval? = nil) {
        guard let body = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return }
        let content = UNMutableNotificationContent()
        let aps = body["aps"] as? [String: Any]
        if let alert = aps?["alert"] as? [String: Any] {
            content.title = alert["title"] as? String ?? ""
            content.subtitle = alert["subtitle"] as? String ?? ""
            content.body = alert["body"] as? String ?? ""
        } else if let payload = PushPayload(userInfo: body) {
            // No alert given: the text the Worker writes for this payload (`PushBanner` matches its `alert`).
            let banner = PushBanner(payload: payload)
            content.title = banner.title
            content.subtitle = banner.subtitle ?? ""
            content.body = banner.body
        }
        // An unsealed push keeps the category APNs delivers it under, so its long look is the content extension's.
        if let category = aps?["category"] as? String { content.categoryIdentifier = category }
        content.threadIdentifier = aps?["thread-id"] as? String ?? ""
        content.userInfo = body.filter { $0.key != "aps" }
        let keys = PushKeys.current()
        // The extension's own chain (NotificationService).
        let service = ServicePush()
        let served = service.withheld(content, keys: keys) ?? service.opened(content, keys: keys)
            ?? service.inert(content, trust: keys?.trust()) ?? service.categorized(content) ?? content
        // The extension's last step too: a chat muted on this phone arrives quietly.
        let opened = PushChatMutes.live().quieted(served) ?? served
        let trigger = delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        let request = UNNotificationRequest(identifier: "dev-service-push-\(UUID().uuidString)", content: opened, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Logger(subsystem: "dev.cmux.mobile", category: "push").error("simulated service push: \(String(describing: error), privacy: .public)") }
        }
    }
}
#endif
