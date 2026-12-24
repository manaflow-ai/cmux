#if DEBUG && os(iOS)
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileNotifications
import Foundation
import UIKit

/// `-cmux-mobile-demo chief-away`: Chief on a Mac whose link takes 6 s to come back, as after a
/// while in the background, and who says something each time the app is away. What the phone does
/// about it is the app's own ``ChiefBackgroundSync``; only the Mac is a stand-in (the mock Chief).
///
/// `CMUX_MOBILE_CHIEF_AWAY`:
/// - `wake` (default): the wake a Chief push gives reaches the Mac.
/// - `push`: the same, but only a real push wakes the app (`xcrun simctl push`), nothing here does.
/// - `offline`: the Mac is not reached until the app is open; the notifications were shown.
/// - `none`: no wake and no notification, as before this existed.
///
/// `CMUX_MOBILE_CHIEF_AWAY_COUNT`: how many messages (1). `CMUX_MOBILE_CHIEF_AWAY_RELAUNCH=1`: this
/// launch is the return, after the app was ended while away.
@MainActor
final class ChiefAwayDemo {
    static let shared = ChiefAwayDemo()

    static let mac = "demo-away"
    static let linkDelay: Duration = .seconds(6)

    private let mode: String
    private let count: Int
    private let relaunched: Bool
    private var observers: [any NSObjectProtocol] = []
    private var wake: UIBackgroundTaskIdentifier = .invalid
    private var session: ChiefSession { .shared }

    private init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        mode = environment["CMUX_MOBILE_CHIEF_AWAY"] ?? "wake"
        count = environment["CMUX_MOBILE_CHIEF_AWAY_COUNT"].flatMap(Int.init) ?? 1
        relaunched = environment["CMUX_MOBILE_CHIEF_AWAY_RELAUNCH"] == "1"
    }

    func start() async {
        let sync = ChiefBackgroundSync.shared
        sync.kept = ShownChiefMessages(store: PushMemoryStore())
        sync.read = { [weak self] in await self?.readFromMac() ?? .failed }
        session.macID = Self.mac
        session.status = nil
        if relaunched {
            session.use(ChiefOfflineBackend(waitsForLink: true))
            if mode == "offline" { showNotifications() }
            sync.showNotified()
            await linkReturns()
        } else {
            session.use(ChiefMockBackend())
        }
        // As the signed-in app does at launch: iOS hands a push's payload only to a registered app
        // (the simulator build needs the aps-environment entitlement for it).
        if mode == "push" { UIApplication.shared.registerForRemoteNotifications() }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.left() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // The socket died with the suspension; the new link is up some seconds later.
                    self?.session.use(ChiefOfflineBackend(waitsForLink: true))
                    Task { await self?.linkReturns() }
                }
            },
        ]
    }

    private func left() {
        switch mode {
        case "wake":
            // The background time a push's wake has.
            wake = UIApplication.shared.beginBackgroundTask()
            Task {
                _ = await ChiefBackgroundSync.shared.run(.push)
                UIApplication.shared.endBackgroundTask(wake)
            }
        case "offline": showNotifications()
        default: break
        }
    }

    private func readFromMac() async -> ChiefBackgroundSync.Outcome {
        let before = session.newestKnownSeq
        let mac = await macChief()
        session.use(mac)
        let session = session, count = count
        let read = await ObservationWait({ session.isConnected && session.newestKnownSeq >= before + count }, budget: .seconds(10)).value
        return read ? .news : .failed
    }

    private func linkReturns() async {
        try? await Task.sleep(for: Self.linkDelay) // demo pace: the time a link takes, not a synchronization
        session.use(await macChief())
    }

    /// The Mac's Chief with what it said while the phone was away.
    private func macChief() async -> ChiefMockBackend {
        let chief = ChiefMockBackend()
        for text in Self.said(count) { await chief.post(text) }
        return chief
    }

    /// The notifications of those messages, kept as the service extension keeps them.
    private func showNotifications() {
        guard let user = PushReplies.shared.auth?.user?.id else { return }
        let now = Int(Date().timeIntervalSince1970)
        for (index, text) in Self.said(count).enumerated() {
            let payload = PushPayload(mac: Self.mac, macName: "Mac Studio", kind: .chief, eventId: "away-\(index)",
                                      conversationId: ChiefMockBackend.conversationID, body: text, postedAt: now + index + 1)
            ChiefBackgroundSync.shared.kept?.record(userInfo: payload.userInfo, user: user)
        }
    }

    static func said(_ count: Int) -> [String] {
        (1...max(1, count)).map { count == 1 ? "The release build passed. It is ready to install." : "Update \($0) of \(count): the checks passed." }
    }
}
#endif
