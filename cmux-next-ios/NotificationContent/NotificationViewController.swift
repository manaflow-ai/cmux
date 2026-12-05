import CmuxMobileNotifications
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The long-press view of every cmux notification (verify/rich-push.md
/// "Expanded view"). It has no link to the Mac: what it sends goes to the
/// App Group outbox (or, in a build without the App Group, the push keychain
/// group under this notification's request id: `PushHandover`), and the app (opened by `performNotificationDefaultAction`)
/// sends it over that Mac's link, signing an answer or an Allow.
///
/// Replying is the system's own text field at the bottom (the category's
/// Reply action), which sends in the background. As in Messages, "+" in the
/// view attaches photos and files: they are staged for this notification and
/// the app sends them with the Reply. No Reply button stands beside the field.
final class NotificationViewController: UIViewController, @MainActor UNNotificationContentExtension {
    private let model = NotificationContentModel()
    private var host: UIHostingController<NotificationContentView>?
    private var loading: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: NotificationContentView(model: model))
        host.view.backgroundColor = .clear
        host.sizingOptions = .preferredContentSize
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        self.host = host
        model.send = { [weak self] action in self?.send(action) }
        model.openApp = { [weak self] in self?.extensionContext?.performNotificationDefaultAction() }
        model.presentPicker = { [weak self] picker in self?.present(picker, animated: true) }
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        fitHeight()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        fitHeight()
    }

    /// The card's height at its real width. The hosting controller's own preferred size is the
    /// content's ideal size, measured with no width, so wrapped text (a long command, a file
    /// path, a last message) counted as one line and the system clipped the card top and bottom.
    private func fitHeight() {
        guard let host, view.bounds.width > 0 else { return }
        let width = view.bounds.width
        let height = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up)
        guard abs(preferredContentSize.height - height) > 0.5 || preferredContentSize.width != width else { return }
        preferredContentSize = CGSize(width: width, height: height)
    }

    // UserNotificationsUI calls the extension on the main thread (an isolated conformance).
    func didReceive(_ notification: UNNotification) {
        // Opened again from its box; an unsealed one from a Mac that seals, or a
        // stale one, shows without rows, Submit or composer (PR B security review H1).
        let content = notification.request.content
        let verdict = PushTrustGate.current().verdict(
            userInfo: content.userInfo,
            shown: PushTrustGate.Shown(title: content.title, subtitle: content.subtitle, body: content.body,
                                       category: content.categoryIdentifier))
        let (payload, actionable): (PushPayload?, Bool) = switch verdict {
        case .trusted(let p): (p, true)
        case .openOnly(let p): (p, false)
        case .refused: (nil, false)
        }
        model.actionable = actionable
        // The push shows at once; the App Group's outbox and snapshot join it once resolved.
        model.load(payload: payload, group: nil, date: notification.date, requestID: notification.request.identifier)
        // The App Group (outbox, chat snapshot) and the shared Require Face ID
        // choice are read off the main thread. A build signed without the
        // App Group shows the push alone and offers "Open in app" only.
        loading?.cancel()
        loading = Task { [weak self] in
            let (group, preference) = await Task.detached(priority: .userInitiated) { () -> (PushAppGroup?, Bool) in
                let group = await PushAppGroup.resolved()
                return (group, PushSharedPreference.live(group: group).requireFaceID)
            }.value
            guard let self, !Task.isCancelled else { return }
            if group != nil { self.model.load(payload: payload, group: group) }
            // The notification's own buttons: a question's options, the permission's offers; never
            // a Reply button next to the system's reply field. With previews off the static buttons
            // stay (review L1); Require Face ID opens the app (L2).
            if let payload, actionable,
               let actions = PushActions(requireFaceID: preference).extensionActions(for: payload, replyField: true) {
                self.extensionContext?.notificationActions = actions
            }
        }
    }

    /// Buttons go on to the app delegate, which owns delivery (and signing).
    func didReceive(_ response: UNNotificationResponse, completionHandler completion: @escaping (UNNotificationContentExtensionResponseOption) -> Void) {
        completion(.dismissAndForwardAction)
    }

    /// A row, Submit or the composer: hand the reply to the app, then open it on the chat.
    private func send(_ action: PushReply.Action) {
        guard let payload = model.payload, let reply = PushReply(payload: payload, action: action) else {
            extensionContext?.performNotificationDefaultAction()
            return
        }
        // One reply per long look: a second tap while the first is handed over does nothing.
        // The write finishes before the app opens: the app takes the reply on that open.
        guard sending == nil else { return }
        sending = Task { [weak self, model] in
            do {
                try await model.handOver(reply)
                model.sent = true
            } catch {
                model.failure = String(localized: "Couldn't hand this to cmux. Open the app to answer.")
            }
            self?.extensionContext?.performNotificationDefaultAction()
        }
    }
}
