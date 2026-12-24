#if os(iOS)
@preconcurrency import BackgroundTasks
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileNotifications
import Foundation
import OSLog
import UIKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "chief-refresh")

/// Chief's messages are on the phone before the app is opened (Lawrence, 2026-12: "i have to focus
/// app before updates (to chief) come in"). The link to the Mac only came back once the app was
/// active, so each open began by connecting and then showed what was new.
///
/// - Each Chief reply's push wakes the app (`content-available`, also when notifications are off),
///   and an app refresh task does when iOS finds a moment for one. Both bring back the link of
///   Chief's Mac alone, read into the conversation and its store on disk, and rest it again
///   (``LiveCoordinator/refreshChief(within:)``).
/// - iOS wakes no app the person swiped away, and spaces its wakes as it likes. The notification
///   extension runs for each alert all the same and keeps what it showed (``ShownChiefMessages``);
///   that goes under the kept transcript until the Mac's own copy arrives.
@MainActor
public final class ChiefBackgroundSync {
    public static let shared = ChiefBackgroundSync()

    /// Info.plist `BGTaskSchedulerPermittedIdentifiers` (project.yml).
    static let taskIdentifier = "dev.cmux.mobile.chief-refresh"
    /// iOS gives a wake about 30 s; the rest is for the last write and the snapshot.
    static let budget: Duration = .seconds(22)
    /// The soonest the next app refresh is worth it: a push wakes the app for each reply.
    static let refreshInterval: TimeInterval = 15 * 60

    enum Trigger: String { case push, refresh }

    enum Outcome: Equatable {
        case news, current, failed

        var fetchResult: UIBackgroundFetchResult {
            switch self {
            case .news: .newData
            case .current: .noData
            case .failed: .failed
            }
        }
    }

    /// Reads Chief's messages once (tests and the `chief-away` demo replace it).
    var read: (@MainActor () async -> Outcome)?
    var kept: ShownChiefMessages? = .live()
    private var running: Task<Outcome, Never>?
    /// A push came while a read ran: that read may have missed its message.
    private var again = false
    /// Another read follows the running one (tests).
    var hasAnotherToRead: Bool { again }

    var isRunning: Bool { running != nil }

    init() {}

    // MARK: Wakes

    /// Whether a push is a Chief message's: its kind is in the clear also when it is sealed.
    static func isChiefMessage(_ userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo[PushPayload.userInfoKey] as? [String: Any])?["kind"] as? String == PushKind.chief.rawValue
    }

    func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: .main) { task in
            MainActor.assumeIsolated { ChiefBackgroundSync.shared.refresh(task) }
        }
        if !registered { log.error("chief refresh: the system refused the background task") }
    }

    private func refresh(_ task: BGTask) {
        // The next one is asked for first: a refresh that is cut short must not be the last.
        schedule()
        task.expirationHandler = { Task { @MainActor in ChiefBackgroundSync.shared.running?.cancel() } }
        Task { @MainActor in
            let outcome = await run(.refresh)
            task.setTaskCompleted(success: outcome != .failed)
        }
    }

    private func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.refreshInterval)
        // Off in iOS Settings (Background App Refresh), or a simulator: the push and the return remain.
        do { try BGTaskScheduler.shared.submit(request) } catch {
            log.info("chief refresh: not scheduled: \(String(describing: error), privacy: .public)")
        }
    }

    /// Reads Chief's messages now; wakes that overlap share one read, and one more follows for a
    /// push that came during it.
    func run(_ trigger: Trigger) async -> Outcome {
        if let running {
            again = again || trigger == .push
            return await running.value
        }
        let started = ContinuousClock.now
        let task = Task { @MainActor () -> Outcome in
            var outcome: Outcome
            repeat {
                again = false
                let next = await (read ?? readFromMac)()
                outcome = next
            } while again && !Task.isCancelled && ContinuousClock.now - started < Self.budget / 2
            return outcome
        }
        running = task
        let outcome = await task.value
        running = nil
        again = false
        log.info("chief refresh by \(trigger.rawValue, privacy: .public): \(String(describing: outcome), privacy: .public) in \(String(describing: ContinuousClock.now - started), privacy: .public)")
        return outcome
    }

    private func readFromMac() async -> Outcome {
        let started = ContinuousClock.now
        // A notification shown after the read began may be about a message it missed: it stays.
        let from = Date()
        sceneCame = false
        let replies = PushReplies.shared
        var result: LiveCoordinator.ChiefRefresh = .unreachable
        await replies.withCoordinator { coordinator in
            guard let coordinator else { return }
            result = await coordinator.refreshChief(within: Self.budget)
        }
        // The system built the app's scene during a cold wake: its coordinator has the link now.
        if result == .unreachable, sceneCame {
            result = await refreshOnScene(within: Self.budget - (ContinuousClock.now - started)) ?? result
        }
        guard case .current(let news) = result else { return .failed }
        forgetShown(through: from)
        return news ? .news : .current
    }

    private var sceneCame = false

    /// The scene's coordinator reads instead, while the app is still away (in front it reads by itself).
    private func refreshOnScene(within budget: Duration) async -> LiveCoordinator.ChiefRefresh? {
        guard budget > .zero, UIApplication.shared.applicationState == .background else { return nil }
        // A task of its own: this one was cancelled to make way.
        return await Task { @MainActor in
            guard await ObservationWait({ PushReplies.shared.attached != nil }, budget: min(budget, .seconds(5))).value,
                  let live = PushReplies.shared.attached else { return nil }
            return await live.refreshChief(within: budget)
        }.value
    }

    /// The app's scene is here and wants the device's one socket: a cold read stops at once.
    func sceneArrived() {
        sceneCame = true
        running?.cancel()
    }

    // MARK: The app leaves and returns

    /// The app went to the background. What Chief said until now is in the conversation when its
    /// link was up, so no notification from before is shown under it later.
    func appLeft() {
        guard PushReplies.shared.auth?.isMock != true || read != nil else { return }
        schedule()
        if ChiefSession.shared.isConnected { forgetShown(through: Date()) }
    }

    func appReturns() { showNotified() }

    /// What Chief's notifications said, under the kept transcript until the Mac's copies arrive.
    func showNotified() {
        guard let kept, let user = accountID else { return }
        // task-owner: one keychain read off the main thread
        Task {
            let messages = await Task.detached(priority: .userInitiated) { kept.messages(user: user) }.value
            guard !messages.isEmpty, user == accountID else { return }
            ChiefSession.shared.showNotified(messages)
        }
    }

    private var accountID: String? {
        guard let auth = PushReplies.shared.auth, auth.isSignedIn else { return nil }
        return auth.user?.id
    }

    private func forgetShown(through date: Date) {
        guard let kept, let mac = ChiefSession.shared.macID else { return }
        // task-owner: keychain deletes off the main thread; nothing waits on them
        Task.detached(priority: .utility) { kept.forget(mac: mac, through: date) }
    }
}
#endif
