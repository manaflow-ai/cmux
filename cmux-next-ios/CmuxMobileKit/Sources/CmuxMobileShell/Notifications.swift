#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileScreenSharing
import CmuxMobileSettings
import Foundation
import OSLog
import Observation
import UIKit
import UserNotifications

private let log = Logger(subsystem: "dev.cmux.mobile", category: "push")

/// What a push from the Mac points at (PROTOCOL.md "Push notifications"):
/// the screen a tap opens, on that push's Mac.
public struct NotificationRoute: Equatable, Sendable {
    public var kind: String
    public var mac: String?
    public var sessionID: String?
    public var workspaceID: String?
    public var tabID: String?
    public var conversationID: String?
    /// A Cloud notification retains its machine and team; it is never resolved
    /// as a local acpmux session with a coincidentally equal id.
    public var cloud: CloudChatAttention?
    /// A cmux link the person opened (kind `link`): resolved by the Mac's public ids, not a push's.
    public var link: CmuxLink?

    public init(kind: String, mac: String? = nil, sessionID: String? = nil, workspaceID: String? = nil, tabID: String? = nil,
                conversationID: String? = nil, link: CmuxLink? = nil, cloud: CloudChatAttention? = nil) {
        self.cloud = cloud
        self.link = link
        self.kind = kind
        self.mac = mac
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.conversationID = conversationID
    }

    init(_ payload: PushPayload) {
        self.init(kind: payload.kind.rawValue, mac: payload.mac, sessionID: payload.sessionId, workspaceID: payload.workspaceId,
                  tabID: payload.tabId, conversationID: payload.conversationId)
    }

    init(_ reply: PushReply) {
        self.init(kind: reply.kind.rawValue, mac: reply.mac, sessionID: reply.sessionId, workspaceID: reply.workspaceId,
                  tabID: reply.tabId, conversationID: reply.conversationId)
    }

    /// Reads `userInfo["cmuxMobile"]`; nil for anything else.
    init?(userInfo: [AnyHashable: Any]) {
        if let cloud = CloudChatAttention(userInfo: userInfo) {
            self.init(kind: "cloud", cloud: cloud)
            return
        }
        guard let payload = PushPayload(userInfo: userInfo) else { return nil }
        self.init(payload)
    }
}

/// Hands notification taps to the shell, and asks it whether a notification's
/// screen is already on screen (then no banner shows). A route set before the
/// shell exists (a cold launch) waits here until it does.
@MainActor
@Observable
public final class NotificationRouter {
    public static let shared = NotificationRouter()

    /// A tapped notification the shell has not opened yet.
    public private(set) var pending: NotificationRoute?
    /// When `pending` was set: past `waitBudget` it opens the Feed (review #4).
    @ObservationIgnored private(set) var pendingSince: ContinuousClock.Instant?
    /// How long a route waits for its Mac's tree before it settles for the Feed.
    static let waitBudget: Duration = .seconds(10)
    @ObservationIgnored var clock: any Clock<Duration> = ContinuousClock()
    /// Each new tap owns a separate timeout, even if it names the same route.
    @ObservationIgnored private(set) var routeGeneration: UInt64 = 0
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    /// Settings → Require Face ID has the app locked (AppLock): replies that
    /// wait until it is unlocked.
    public internal(set) var appLocked = false {
        didSet { if !appLocked { PushReplies.shared.appStateChanged() } }
    }
    /// Set by the shell: whether this route's screen is what the user is looking at.
    @ObservationIgnored var isShowing: (NotificationRoute) -> Bool = { _ in false }

    init() {}

    func open(_ payload: PushPayload) {
        set(NotificationRoute(payload))
    }

    func open(reply: PushReply) {
        set(NotificationRoute(reply))
    }

    /// Opens a cmux link (Safari, Messages, Notes, a QR code, or a tap in a
    /// chat) the way a tapped notification opens: now, or once a Mac's tree
    /// lists what it names.
    public func open(link: CmuxLink) {
        set(NotificationRoute(kind: "link", link: link))
    }

    /// Each tap owns a fresh wait budget. Cancelling an earlier route also
    /// releases its timeout task; the generation guards a late clock callback.
    func set(_ route: NotificationRoute?, at now: ContinuousClock.Instant = .now) {
        routeGeneration &+= 1
        expiryTask?.cancel()
        expiryTask = nil
        pending = route
        pendingSince = route == nil ? nil : now
        guard let route else { return }
        let generation = routeGeneration
        let clock = clock
        expiryTask = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: Self.waitBudget) }
            catch { return }
            self?.expireIfCurrent(route, generation: generation)
        }
    }

    /// Called by the owning timeout. Equality of routes alone cannot identify
    /// a tap: two taps on the same notification have different waiting budgets.
    func expireIfCurrent(_ route: NotificationRoute, generation: UInt64) {
        guard routeGeneration == generation, pending == route else { return }
        expired += 1
    }

    /// Bumped when a waiting route's budget ends (the shell then opens the Feed).
    public private(set) var expired = 0

    func isExpired(at now: ContinuousClock.Instant = .now) -> Bool {
        pendingSince.map { now - $0 > Self.waitBudget } ?? false
    }

    /// The route was opened (or settled for the Feed).
    func opened() {
        set(nil)
    }

    /// The person went to another screen while a route waited: it is dropped.
    func userNavigated() {
        if pending != nil { set(nil) }
    }
}

/// Whether an iPhone installation can register with APNs. A permission
/// changed in the iOS Settings app is just as valid as an in-app grant.
enum APNsRegistrationDecision {
    static func shouldRegister(push: Bool, authorization: UNAuthorizationStatus) -> Bool {
        push && [.authorized, .provisional, .ephemeral].contains(authorization)
    }
}

/// The scene-based app delegate does not get applicationDidBecomeActive.
/// Observe UIApplication's foreground notification once and use the exact
/// same authorization check at launch and on return from iOS Settings.
@MainActor
final class APNsActivationObserver {
    private let center: NotificationCenter
    private let refresh: @MainActor () -> Void
    private var token: NSObjectProtocol?

    init(center: NotificationCenter = .default, refresh: @escaping @MainActor () -> Void) {
        self.center = center
        self.refresh = refresh
    }

    func start() {
        guard token == nil else { return }
        token = center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    func stop() {
        if let token { center.removeObserver(token) }
        token = nil
    }
}

/// The app delegate: remote-notification registration and notification
/// presentation, taps and buttons. Notification permission is asked in setup
/// (or Settings → Notifications); on launch and each foreground return,
/// register whenever the OS currently permits it.
@MainActor
public final class CmuxMobileAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private var apnsObserver: APNsActivationObserver?

    public func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // The App Group resolves once, off the main thread (its lookup is a synchronous XPC).
        PushAppGroup.prime()
        PushReplies.shared.registerCategories()
        // One notification per Chief reply: the Mac's push when this phone gets them, else the app's own alert.
        ChiefAlerts.shared.macPushesReplies = { PushRegistration.shared.receivesChiefPushes }
        // A cmux link tapped in a chat, the Feed or Chief opens here, not in Safari.
        CmuxLinkOpener.shared.handler = { NotificationRouter.shared.open(link: $0) }
        // Mute Chat Notifications: the chats muted on this phone, in the store the notification
        // extension reads. One task off the main thread reads the list, then writes each change
        // in order (only the newest waiting one), so a quick mute and unmute ends as the person left it.
        let mutes = PushChatMutes.live()
        let (changes, saving) = AsyncStream<Set<String>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        ChatMuteList.shared.save = { saving.yield($0) }
        Task.detached(priority: .utility) {
            let stored = mutes.muted()
            await MainActor.run { ChatMuteList.shared.load(stored) }
            for await keys in changes { mutes.save(keys) }
        }
        #if DEBUG && targetEnvironment(simulator)
        SimulatedServiceExtension.deliverIfAsked()
        SimulatedServiceExtension.registerStandInTokenIfAsked()
        #endif
        // Returning from iOS Settings can be the *first* time permission is on
        // in this process. Registration is idempotent and refreshes the token.
        let observer = APNsActivationObserver { [weak self] in self?.registerPushIfAllowed() }
        apnsObserver = observer
        observer.start()
        return true
    }

    private func registerPushIfAllowed() {
        guard BuildCapabilities.current.push else { return }
        Task { @MainActor in
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            let registers = APNsRegistrationDecision.shouldRegister(push: true, authorization: status)
            log.info("APNs: authorization \(status.rawValue, privacy: .public), asks for a token: \(registers, privacy: .public)")
            if registers {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    /// Portrait on a phone's screen everywhere but a Mac's shared screen, which turns with the
    /// phone; an unfolded foldable's screen turns everywhere.
    public func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ScreenSharingOrientation.shared.allowed(in: window)
    }

    public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRegistration.shared.didRegister(deviceToken: deviceToken)
    }

    public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        log.error("APNs registration failed: \(String(describing: error), privacy: .public)")
    }

    /// A push while the app is in front. The completion handler form, called on
    /// the main thread, like `didReceive`: the async form of a
    /// UNUserNotificationCenterDelegate method calls UIKit's handler from a
    /// background thread (NotificationDelegateThreadTests).
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                                   withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        let route = NotificationRoute(userInfo: notification.request.content.userInfo)
        let payload = PushPayload(userInfo: notification.request.content.userInfo)
        let chatMac = payload?.kind == .chief || payload?.kind == .terminal ? nil : payload?.mac
        let chatSession = payload?.sessionId
        Task { @MainActor in
            let showing = route.map { NotificationRouter.shared.isShowing($0) } ?? false
            // A chat muted on this phone (Mute Chat Notifications): into Notification Center only.
            if let chatMac, let chatSession, ChatMuteList.shared.isMuted(mac: chatMac, session: chatSession) {
                return completionHandler(showing ? [] : [.list])
            }
            completionHandler(showing ? [] : [.banner, .list, .sound])
        }
    }

    /// Taps and buttons. iOS keeps a background launch alive until the
    /// completion handler runs, so a background reply is delivered (or fails)
    /// first. The handler must run on the main thread: UIKit updates the app's
    /// snapshot in it and aborts off the main thread (verify/push-matrix.md,
    /// failure 2: the async form returned on a background thread and every
    /// notification button crashed the app; TestFlight 1.2.0 (20261023213712)
    /// crashed the same way on a plain tap). Never make this `async`:
    /// NotificationDelegateThreadTests fails if the handler leaves the main thread.
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                                   withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        // Only Sendable values cross to the main actor.
        let content = response.notification.request.content
        let userInfo = content.userInfo
        // Cloud pushes navigate only. Approval/reply buttons keep the existing
        // signed Mac payload path below; no Cloud payload can authorize one.
        if let cloud = CloudChatAttention(userInfo: userInfo) {
            let opens = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            Task { @MainActor in
                if opens { NotificationRouter.shared.set(NotificationRoute(kind: "cloud", cloud: cloud)) }
                completionHandler()
            }
            return
        }
        // The app's own Chief alert (ChiefAlerts): it carries no `cmuxMobile`
        // payload, so the trust gate refused it and the tap opened nothing.
        if let route = ChiefAlerts.route(userInfo: userInfo, actionIdentifier: response.actionIdentifier) {
            let kind = route.kind, mac = route.mac, conversation = route.conversationID
            Task { @MainActor in
                NotificationRouter.shared.set(NotificationRoute(kind: kind, mac: mac, conversationID: conversation))
                completionHandler()
            }
            return
        }
        let shown = PushTrustGate.Shown(title: content.title, subtitle: content.subtitle, body: content.body,
                                        category: content.categoryIdentifier)
        // Only the app's own (local) notifications may carry a retry (review H1).
        let fromPush = response.notification.request.trigger is UNPushNotificationTrigger
        var read = PushReplies.Response(actionIdentifier: response.actionIdentifier,
                                        text: (response as? UNTextInputNotificationResponse)?.userText,
                                        userInfo: userInfo, fromPush: fromPush, retries: PushRetryStore.app, shown: shown)
        // Reply sends what the long look's "+" attached to this notification with its text.
        let requestID = response.notification.request.identifier
        let reply = response.actionIdentifier == PushAction.reply.identifier
        let opened = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if reply { read.attachments = await PushReplies.stagedAttachments(for: requestID) }
            // An option row, Submit or answer in the long look of a build without the App Group.
            if opened { read.handover = await PushReplies.handedOver(for: requestID) }
            await PushReplies.shared.handle(read)
            completionHandler()
        }
    }
}

/// Settings → Devices and account deletion over the live coordinator.
@MainActor
final class LiveDeviceDirectory: SettingsDeviceDirectory {
    private weak var live: LiveCoordinator?

    init(live: LiveCoordinator) {
        self.live = live
    }

    var relayAvailable: Bool? { live?.relayAvailable }

    struct NotSignedIn: Error {}

    private static let presenceSuffix = " (presence)"

    /// The service's devices, a phone's link and presence ids folded into one row.
    func devices() async throws -> [SettingsDevice] {
        guard let live else { return [] }
        let all = try await live.myDevices()
        let own = live.ownDeviceIDs
        var out: [SettingsDevice] = []
        for device in all where device.kind == "mac" {
            out.append(SettingsDevice(ids: [device.deviceId], kind: .mac, name: device.name, online: device.online ?? false,
                                      lastSeenAt: device.lastSeenDate, addedAt: device.createdDate, isThisDevice: false, receivesNotifications: false,
                                      machineID: device.machineId, teamID: device.teamId))
        }
        let phones = all.filter { $0.kind == "phone" }
        let presence = phones.filter { $0.name.hasSuffix(Self.presenceSuffix) }
        for phone in phones where !phone.name.hasSuffix(Self.presenceSuffix) {
            let mine = own.contains(phone.deviceId)
            // The presence id that goes with this phone: our own, or the only one with its name in its team.
            let partners = presence.filter {
                mine ? own.contains($0.deviceId) : ($0.teamId == phone.teamId && $0.name == phone.name + Self.presenceSuffix)
            }
            let sameName = phones.filter { $0.name == phone.name && $0.teamId == phone.teamId }.count
            let ids = [phone.deviceId] + (partners.count == 1 && (mine || sameName == 1) ? [partners[0].deviceId] : [])
            out.append(SettingsDevice(ids: ids, kind: .phone, name: phone.name, online: nil, lastSeenAt: phone.lastSeenDate,
                                      addedAt: phone.createdDate, isThisDevice: mine, receivesNotifications: phone.push ?? false))
        }
        // The id last: Macs that share a name keep one order across loads.
        return out.sorted { ($0.kind == .mac ? 0 : 1, $0.isThisDevice ? 0 : 1, $0.name, $0.id) < ($1.kind == .mac ? 0 : 1, $1.isThisDevice ? 0 : 1, $1.name, $1.id) }
    }

    func remove(_ device: SettingsDevice) async throws {
        guard let live else { throw NotSignedIn() }
        do {
            for id in device.ids { try await live.removeDevice(id: id) }
        } catch {
            throw LiveAPI.removalMessage(for: error)
        }
    }

    func deleteAccountData() async throws {
        guard let live else { throw NotSignedIn() }
        try await live.deleteAccountData()
    }

    func removeThisPhoneFromMacs() async {
        await live?.removeThisPhoneFromMacs()
    }

    func connectivityHealth(window: String, macDeviceId: String?) async throws -> SettingsConnectivityHealth {
        guard let live else { throw NotSignedIn() }
        async let summaryTask = live.connectivitySummary(window: window, macDeviceId: macDeviceId)
        async let seriesTask = live.connectivitySeries(window: window, macDeviceId: macDeviceId)
        async let eventsTask = live.connectivityEvents(window: window, macDeviceId: macDeviceId, limit: 80)
        let (summary, series, events) = try await (summaryTask, seriesTask, eventsTask)
        return SettingsConnectivityHealth(
            window: summary.window,
            totals: .init(
                samples: summary.totals.samples,
                dialOk: summary.totals.dialOk,
                dialFail: summary.totals.dialFail,
                connectSuccessRate: summary.totals.connectSuccessRate,
                linkDrops: summary.totals.linkDrops,
                shortLivedDrops: summary.totals.shortLivedDrops,
                roams: summary.totals.roams,
                probeTimeouts: summary.totals.probeTimeouts,
                standbyPromotes: summary.totals.standbyPromotes,
                signalingDrops: summary.totals.signalingDrops,
                silentReaps: summary.totals.silentReaps,
                macReplaces: summary.totals.macReplaces,
                acpmuxRecovers: summary.totals.acpmuxRecovers,
                pathSwitches: summary.totals.pathSwitches,
                setupP50Ms: summary.totals.setupP50Ms,
                setupP95Ms: summary.totals.setupP95Ms,
                rttP50Ms: summary.totals.rttP50Ms,
                rttP95Ms: summary.totals.rttP95Ms,
                avgLossPct: summary.totals.avgLossPct,
                pathMix: summary.totals.pathMix
            ),
            macs: summary.macs.map {
                .init(deviceId: $0.deviceId, name: $0.name, online: $0.online, samples: $0.samples,
                      drops: $0.drops, shortLivedDrops: $0.shortLivedDrops, rttP50Ms: $0.rttP50Ms, lastPath: $0.lastPath)
            },
            buckets: series.buckets.map {
                .init(ts: $0.ts, rttP50Ms: $0.rttP50Ms, rttP95Ms: $0.rttP95Ms, direct: $0.direct,
                      turn: $0.turn, turnTls: $0.turnTls, httpsRelay: $0.httpsRelay, drops: $0.drops,
                      shortLivedDrops: $0.shortLivedDrops, roams: $0.roams)
            },
            events: events.map {
                .init(id: $0.id, ts: $0.ts, source: $0.source, kind: $0.kind, macDeviceId: $0.macDeviceId,
                      transport: $0.transport, path: $0.path, setupMs: $0.setupMs, rttMs: $0.rttMs,
                      durationMs: $0.durationMs, detail: $0.detail)
            }
        )
    }
}
#endif

#if DEBUG && os(iOS)
/// DEBUG mock mode only (Settings → Developer → Mock): Settings →
/// Devices over the sample store, so the removal UI can be exercised
/// and captured without a signed-in Mac. Compiled out of Production.
@MainActor
final class MockDeviceDirectory: SettingsDeviceDirectory {
    private let store: AppStore

    init(store: AppStore) {
        self.store = store
    }

    var relayAvailable: Bool? { nil }

    func devices() async throws -> [SettingsDevice] {
        store.teams.flatMap(\.macs).reduce(into: [SettingsDevice]()) { out, mac in
            guard !out.contains(where: { $0.id == mac.id }) else { return }
            out.append(SettingsDevice(ids: [mac.id], kind: .mac, name: mac.name, online: mac.isOnline, lastSeenAt: mac.lastSeenAt,
                                      isThisDevice: false, receivesNotifications: false))
        }
    }

    func remove(_ device: SettingsDevice) async throws {
        for id in device.ids { store.forgetMac(id) }
    }

    func deleteAccountData() async throws {}

    func removeThisPhoneFromMacs() async {}

    func connectivityHealth(window: String, macDeviceId: String?) async throws -> SettingsConnectivityHealth {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return SettingsConnectivityHealth(
            window: window,
            totals: .init(
                samples: 24, dialOk: 12, dialFail: 0, connectSuccessRate: 1.0,
                linkDrops: 0, shortLivedDrops: 0, roams: 2, probeTimeouts: 0,
                standbyPromotes: 1, signalingDrops: 0, silentReaps: 0, macReplaces: 0,
                acpmuxRecovers: 0, pathSwitches: 1, setupP50Ms: 220, setupP95Ms: 410,
                rttP50Ms: 14, rttP95Ms: 32, avgLossPct: 0.05, pathMix: ["direct": 20, "turn": 4]
            ),
            macs: store.teams.flatMap(\.macs).map {
                .init(deviceId: $0.id, name: $0.name, online: $0.isOnline, samples: 24,
                      drops: 0, shortLivedDrops: 0, rttP50Ms: 14, lastPath: "direct")
            },
            buckets: [
                .init(ts: nowMs - 3_600_000, rttP50Ms: 16, rttP95Ms: 34, direct: 10, turn: 2, turnTls: 0, httpsRelay: 0, drops: 0, shortLivedDrops: 0, roams: 1),
                .init(ts: nowMs - 1_800_000, rttP50Ms: 12, rttP95Ms: 28, direct: 10, turn: 2, turnTls: 0, httpsRelay: 0, drops: 0, shortLivedDrops: 0, roams: 1),
            ],
            events: [
                .init(id: 1, ts: nowMs - 600_000, source: "phone", kind: "dial_ok", macDeviceId: store.teams.first?.macs.first?.id, transport: "wireguard", path: "direct", setupMs: 220, rttMs: 14, durationMs: nil, detail: nil),
            ]
        )
    }
}
#endif
