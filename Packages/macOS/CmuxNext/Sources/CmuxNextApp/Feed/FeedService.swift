import AppKit
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import CmuxNextFeedClient

/// The app's side of the feed: the daemon's feed client owns the local
/// GitHub poller and update cards; the Feed page draws them.
@MainActor
final class FeedService {
    let apiBaseURL = URL(string: "https://cmux.sh")!
    /// The daemon's `feed.*` ops and their change events.
    let daemon: FeedDaemonClient
    /// Whether the app is active (`AppServices.appActiveSource`), for presence; never the global `NSApp`.
    private let appActive: @MainActor () -> Bool
    private var observers: [MainActorObservation] = []
    private var tasks: [Task<Void, Never>] = []

    init(local: DaemonService?, appActive: @escaping @MainActor () -> Bool) {
        self.appActive = appActive
        daemon = FeedDaemonClient(connection: { [weak local] in local?.connection })
        guard let local else { return }
        follow(local)
        observePresence()
    }

    /// Hands the local daemon's `feed-view-changed` events to the client, and a new connection that
    /// serves the feed as a change of everything (a reconnect lost the events meanwhile).
    private func follow(_ local: DaemonService) {
        let daemon = daemon
        local.store.sideEvents.subscribe { event in
            guard case .unknown(name: FeedDaemonClient.changedEvent, let payload) = event else { return }
            daemon.deliver(FeedDaemonClient.change(payload))
        }
        // task-owner: FeedService.tasks: follows the local daemon's connection; lives with the service.
        tasks.append(Task { [weak self, weak local] in
            for await serving in ObservationStream({ ObservationTrigger(local?.supports(FeedDaemonClient.capability) == true ? local?.connection.map(ObjectIdentifier.init) : nil) }) {
                guard let self, serving.value != nil else { continue }
                daemon.setPresence(active: appActive())
                daemon.restore() // a new daemon starts with the poller off and no update cards
                daemon.deliver(FeedDaemonClient.Change(changed: nil))
            }
        })
    }

    /// Presence for the owner's push rule: active while the app is active and
    /// the screen is awake and unlocked; events only, no heartbeat.
    private func observePresence() {
        let app = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let update: @MainActor (Bool?) -> Void = { [weak self] forced in
            guard let self else { return }
            daemon.setPresence(active: forced ?? self.appActive())
        }
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ forced: Bool?) -> MainActorObservation {
            MainActorObservation(name, center: center) { update(forced) }
        }
        observers = [
            on(app, NSApplication.didBecomeActiveNotification, true),
            on(app, NSApplication.didResignActiveNotification, false),
            on(workspace, NSWorkspace.screensDidSleepNotification, false),
            on(workspace, NSWorkspace.sessionDidResignActiveNotification, false),
            on(workspace, NSWorkspace.willSleepNotification, false),
            on(workspace, NSWorkspace.didWakeNotification, nil),
            on(workspace, NSWorkspace.screensDidWakeNotification, nil),
            on(workspace, NSWorkspace.sessionDidBecomeActiveNotification, nil),
        ]
    }

    var isSignedIn: Bool { false }

    /// Posts an installed update's card (cmux or an agent CLI) through the daemon's integration
    /// owner; the owner's dedupe keeps one card per version. A card no daemon
    /// took stays pending until one does.
    func post(update card: UpdateFeedCard) {
        daemon.keepPosting(item: card.item, key: card.dedupeKey)
    }

    /// Applies the user-owned GitHub connection setting to the daemon's poller.
    func configureGitHub(enabled: Bool, pollIntervalSeconds: Double) {
        daemon.configureGitHub(enabled: enabled, intervalSeconds: pollIntervalSeconds)
    }

    /// Waits until the owner reports the item closed, or the deadline passes; the owner's item.
    @discardableResult
    func waitClosed(_ id: String, until deadline: ContinuousClock.Instant) async -> FeedDaemonItem? {
        await daemon.waitClosed(id, until: deadline)
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        observers = []
    }

    func call(_ path: String, _ body: [String: Any], team: String? = nil) async throws -> [String: Any] {
        throw FeedServiceError.signedOut
    }
}
