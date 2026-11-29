#if os(iOS)
public import CmuxDeviceHub
public import CmuxMobileBrowserStream
import enum CmuxMobileModel.UserFacingError
import struct CmuxMobileModel.BoundedWait
public import Foundation
public import Observation
import UIKit

/// This iPhone as a device of the device hub (docs/device-hub/PROTOCOL.md),
/// for Screen Sharing: it registers the phone (platform `ios`), keeps the User
/// DO socket open, lists the account's Macs and routes the hub's session
/// pushes to the viewer on screen. The Macs stay the hosts: they approve,
/// stream and enforce the scope; the phone only views and sends input.
@MainActor @Observable
public final class ScreenSharingService {
    public enum Status: Equatable, Sendable {
        /// Not started (signed out, or never opened).
        case idle
        case starting
        case ready
        case failed(String)
    }

    /// What the Macs list can truthfully say: one state, so the page never shows "No Macs"
    /// while it is still looking, nor a spinner next to an error.
    public enum Discovery: Equatable, Sendable {
        /// Registering this phone, connecting, or waiting for the first device list.
        case finding
        /// The hub or the device list can't be reached; the message says why.
        case failed(String)
        /// The device list was read: `macs` is the account's Macs, empty or not.
        case listed
    }

    public var discovery: Discovery {
        #if DEBUG
        if let demoDiscovery { return demoDiscovery }
        #endif
        return Self.discovery(status: status, listed: hub?.devicesListed ?? false,
                       listError: hub?.devicesListError?.description, connection: hub?.connection ?? .disconnected)
    }

    /// `ready` only means this phone registered; the list arrives once the socket connects
    /// and reads it, so until then an empty list is "finding", not "no Macs".
    nonisolated static func discovery(status: Status, listed: Bool, listError: String?,
                                      connection: DeviceHubSocket.State) -> Discovery {
        switch status {
        case let .failed(message): return .failed(message)
        case .idle, .starting: return listed ? .listed : .finding
        case .ready:
            if listed { return .listed }
            if let listError { return .failed(listError) }
            switch connection {
            case .replaced: return .failed(String(localized: "Another connection of this iPhone took over."))
            case .removed: return .failed(String(localized: "This iPhone was removed from your devices."))
            case .signedOut: return .failed(String(localized: "This iPhone is signed out of your devices."))
            case .disconnected, .connecting, .connected, .reconnecting: return .finding
            }
        }
    }

    #if DEBUG
    /// DEBUG demo (`-cmux-mobile-screen-sharing-demo MODE`, ScreenSharingDiscoveryDemo.swift): the
    /// page's states with no hub, for recordings of the loading state.
    var demoMode: DemoMode?
    var demoDiscovery: Discovery?
    var demoMacs: [HubDevice] = []
    var demoAccess: [String: DeviceScope] = [:]
    /// Mock mode's Macs (`useMock`).
    @ObservationIgnored var mockMacs: (@MainActor () -> [HubDevice])?
    @ObservationIgnored var demoTask: Task<Void, Never>?
    #endif

    /// The hub's state once it loaded (it follows the hub: a removed or replaced socket fails it).
    public var status: Status { hub.map { Self.status(of: $0.status) } ?? loadStatus }
    /// Before the hub loaded: starting, or why loading this phone's identity failed.
    private var loadStatus: Status = .idle
    /// The hub, once this phone's identity loaded (nil before and after sign-out).
    public private(set) var hub: DeviceHub?
    /// The viewer on screen: one session at a time from this phone.
    public private(set) var viewer: ScreenSharingViewer?
    /// A Mac's screen shown over its link instead (Settings → Transport → Mac Screen over Link);
    /// at most one of this and `viewer` is set.
    public private(set) var linkViewer: ScreenSharingLinkViewer?

    /// The Macs this phone holds a link to, with their `version` capabilities (the shell fills
    /// it; none: Screen Sharing always uses the device hub).
    @ObservationIgnored public var linkedMacs: @MainActor () -> [ScreenSharingLinkedMac] = { [] }
    /// Whether Mac Screen over Link is on (tests replace it).
    @ObservationIgnored var linkSetting: @MainActor () -> Bool = { ScreenSharingLinkRoute.settingOn() }
    /// Opens the main display of the link Mac `macID` (`d~0`), view only; nil when not linked.
    @ObservationIgnored var openMacDisplay: @MainActor (_ macID: String, _ refused: @escaping @MainActor @Sendable (String) -> Void)
        -> StreamedBrowserModel? = { macID, refused in
            StreamedBrowserDirectory.shared.macDisplayModel(display: 0, macID: macID, refused: refused)
        }
    /// Why the tapped Mac can't be shared, shown as an alert over the list (nil: none).
    public internal(set) var alert: ScreenSharingMacAlert?
    /// The person's viewer choices (input mode, quality, stats), kept on this phone.
    public let preferences: ScreenSharingPreferences

    @ObservationIgnored let configuration: Configuration
    /// Runs on each new viewer before its first request (tests swap its hub calls).
    @ObservationIgnored var prepareViewer: (ScreenSharingViewer) -> Void = { _ in }
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// Sessions this phone ended or left: a late ticket for one never starts a stream.
    @ObservationIgnored private var abandoned: Set<String> = []
    /// The sign-out hook already signed this phone out of the hub (its call succeeded).
    @ObservationIgnored private var signedOut = false
    /// Signs this phone out of the hub (tests swap it to fail or count the calls).
    @ObservationIgnored var signOutDevice: @MainActor (DeviceHub) async throws -> Void = { try await $0.signOutDevice() }
    /// The last stop()'s sign-out and socket close (tests wait for it).
    @ObservationIgnored private(set) var stopping: Task<Void, Never>?

    /// Share <Mac> (cmuxterm-hq#18912): what carries this phone's signed approval to the Mac, so the
    /// Mac turns sharing on with nobody at it. Cut 2 of #18912 fills it; until then it is nil and
    /// the tap says sharing from the iPhone isn't available yet, having signed nothing.
    @ObservationIgnored public var shareCarrier: ShareCarrier?
    /// Signs an approval's canonical bytes with this phone's hub key (tests count the calls).
    @ObservationIgnored var signApproval: @Sendable (DeviceIdentity, String) throws -> String = { try $0.sign(canonical: $1) }
    /// How long a shared Mac has to show up as sharing in the list before the tap says it didn't.
    @ObservationIgnored var shareDeadline: Duration = .seconds(30)
    /// The Mac a Share tap is asking (its row spins; nil: none).
    public internal(set) var sharing: PendingSelection?
    @ObservationIgnored var shareTask: Task<Void, Never>?
    /// Why the last Share tap did not get the Mac sharing, as an alert (nil: none).
    public internal(set) var shareProblem: ScreenSharingShareProblem?

    /// Where the hub is and who this phone is to it.
    public struct Configuration: Sendable {
        public var baseURL: URL
        public var bundleIdentifier: String
        public var deviceName: String
        public var tokens: any DeviceHubAccountTokenProvider
        /// The signed-in account: the Macs list it last read draws before the next read (nil: none).
        public var accountID: String?
        /// The build's cloud data space (``DeviceHubBuildSpace``): a tagged Debug build lists and reaches only its
        /// own tag's Macs on the hub, never NIGHTLY's or another tag's of the same account.
        public var buildSpace: DeviceHubBuildSpace

        public init(baseURL: URL, bundleIdentifier: String, deviceName: String, tokens: any DeviceHubAccountTokenProvider,
                    accountID: String? = nil, buildSpace: DeviceHubBuildSpace = .nightly) {
            self.baseURL = baseURL
            self.bundleIdentifier = bundleIdentifier
            self.deviceName = deviceName
            self.tokens = tokens
            self.accountID = accountID
            self.buildSpace = buildSpace
        }
    }

    /// The dev hub accepts the Stack development project DEBUG builds sign in to; every other build uses production.
    public static let developmentHubURL = URL(string: "https://cmux-device-hub-dev.debussy.workers.dev")!
    public static let productionHubURL = URL(string: "https://cmux-device-hub.debussy.workers.dev")!

    /// The hub a build uses: DEBUG builds `CMUX_MOBILE_DEVICE_HUB_URL`, else the tag stack's own hub when the
    /// build's Cloud backend is a tag's stack (`stackHub`, CloudBackendOverride.deviceHub), else the dev hub;
    /// others production.
    public static func hubURL(isDebug: Bool, environment: [String: String], stackHub: URL? = nil) -> URL {
        guard isDebug else { return productionHubURL }
        if let text = environment["CMUX_MOBILE_DEVICE_HUB_URL"], let url = URL(string: text), url.scheme?.hasPrefix("http") == true {
            return url
        }
        return stackHub ?? developmentHubURL
    }

    public init(configuration: Configuration, preferences: ScreenSharingPreferences = ScreenSharingPreferences()) {
        self.configuration = configuration
        self.preferences = preferences
    }

    /// A hub built elsewhere (tests, previews): already loaded, not yet started.
    init(hub: DeviceHub, configuration: Configuration, preferences: ScreenSharingPreferences) {
        self.configuration = configuration
        self.preferences = preferences
        attach(hub)
    }

    /// The account's Macs and Linux desktops, those sharing their screen and online first, then by
    /// name. Until the hub's list is read, the ones the last read list held, so the page draws them
    /// in its first frame instead of "Finding your Macs…" (conn-quiet).
    public var macs: [HubDevice] {
        #if DEBUG
        if demoDiscovery != nil { return demoMacs }
        #endif
        if discovery == .finding { return Self.hosts(preferences.lastMacs(for: configuration.accountID)) }
        guard let hub else { return [] }
        return Self.hosts(hub.otherDevices)
    }

    /// The devices in `devices` whose screen this phone can view, in list order: Macs and Linux
    /// desktops (`DevicePlatform.hostsScreen`), never another iPhone or a device that sent no platform.
    nonisolated static func hosts(_ devices: [HubDevice]) -> [HubDevice] {
        devices.filter { $0.platform?.hostsScreen == true }.sorted(by: listOrder)
    }

    /// Why `mac` can't be shared now, as the list last read it (nil: it can be). Tapping such a
    /// Mac shows this in an alert instead of asking the hub for a session it would refuse.
    public func unavailability(of mac: HubDevice) -> ScreenSharingRefusal? {
        Self.unavailability(of: mac, access: access(to: mac))
    }

    /// Offline first (a Mac that's off can't say whether it shares), then not shared, then
    /// blocked for this phone.
    nonisolated static func unavailability(of mac: HubDevice, access: DeviceScope) -> ScreenSharingRefusal? {
        if !mac.online { return .hostOffline }
        if !mac.macScreenShared { return .notShared }
        if access == .none { return .permissionNone }
        return nil
    }

    /// Sharing and online first, then online, then the rest; by name within each.
    nonisolated static func listOrder(_ lhs: HubDevice, _ rhs: HubDevice) -> Bool {
        let left = lhs.rank, right = rhs.rank
        return left != right ? left < right : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    /// What this phone may do on `mac`'s screen, as the Mac last listed it.
    public func access(to mac: HubDevice) -> DeviceScope {
        #if DEBUG
        if demoDiscovery != nil { return demoAccess[mac.id] ?? .ask }
        #endif
        guard let hub else { return .ask }
        return hub.scope(host: mac.id, viewer: hub.identity.id)
    }

    // MARK: Lifecycle

    /// Opens the hub: loads this phone's identity (off the main thread),
    /// registers it and keeps the socket open. Calling it again while it runs does nothing.
    public func start() {
        #if DEBUG
        if let demoMode { return runDemo(demoMode) }
        #endif
        switch status {
        case .starting, .ready: return
        case .idle, .failed: break
        }
        if let hub {
            // task-owner: one restart of the loaded hub (registration, then its socket)
            Task { await hub.start() }
            return
        }
        loadStatus = .starting
        let configuration = configuration
        startTask = Task { [weak self] in
            let hub: DeviceHub
            do {
                hub = try await DeviceHub.forApp(baseURL: configuration.baseURL, bundleIdentifier: configuration.bundleIdentifier,
                                                 deviceName: configuration.deviceName, platform: .ios, tokens: configuration.tokens,
                                                 buildSpace: configuration.buildSpace)
            } catch {
                guard !Task.isCancelled else { return }
                self?.loadStatus = .failed(UserFacingError.message(error, fallback: "Screen sharing couldn't start."))
                return
            }
            guard let self, !Task.isCancelled else { return }
            attach(hub)
            await hub.start()
        }
    }

    /// Signed out: ends the session on screen, signs this phone out of the hub and forgets it.
    public func stop() {
        startTask?.cancel()
        startTask = nil
        viewer?.close(reason: .signedOut)
        viewer = nil
        closeLinkViewer()
        alert = nil
        pendingSelection = nil
        endShare()
        shareProblem = nil
        // The account's Macs are not the next account's to show.
        preferences.forgetMacs()
        if let hub {
            hub.onSessionPush = nil
            let alreadySignedOut = signedOut
            let signOut = signOutDevice
            // task-owner: one sign-out call (the hub lists this phone offline at once), then the socket closes
            stopping = Task {
                if !alreadySignedOut { try? await signOut(hub) }
                hub.stop()
            }
        }
        hub = nil
        signedOut = false
        loadStatus = .idle
        abandoned = []
    }

    /// Before the account session ends (the auth model's sign-out hook): end the session on
    /// screen and sign this phone out of the hub while the account can still reach it.
    public func signOutBeforeSessionEnds() async {
        guard let hub, !signedOut else { return }
        let viewer = self.viewer
        do {
            try await signOutDevice(hub)
        } catch {
            // The hub never heard the sign-out (a network failure), so it keeps this phone's
            // sessions: end the one on screen with its own /end while the account can still
            // reach the hub, and leave signedOut unset so stop() tries the sign-out again.
            viewer?.close(reason: .signedOut)
            return
        }
        signedOut = true
        // Signing out ended every session of this phone on the hub (reason signed_out); the
        // viewer only stops here, so stop() sends no second /end after the account is gone.
        viewer?.ended(reason: ScreenSharingEndReason.signedOut.rawValue)
    }

    /// The service the signed-in shell runs, for the auth model's sign-out hook.
    public static weak var current: ScreenSharingService?

    /// Refetches everything (pull to refresh).
    public func refresh() async {
        #if DEBUG
        if let demoMode { return runDemo(demoMode) }
        #endif
        guard let hub else { return start() }
        // A failed list (the hub, the list read, or a socket replaced or signed out) starts over;
        // otherwise everything is read again.
        if case .failed = discovery { await hub.start() } else { await hub.refreshAll() }
    }

    /// The list can't be reached for a reason that can pass (the network, the hub, a list read):
    /// the page reads it again on its own. A socket another connection took over, or a phone
    /// removed or signed out of the hub, is not retried: starting again takes the connection
    /// back or registers the phone again, which is the person's choice.
    public var listFailureRetries: Bool {
        guard case .failed = discovery else { return false }
        #if DEBUG
        if demoDiscovery != nil { return true }
        #endif
        switch hub?.connection {
        case .replaced?, .removed?, .signedOut?: return false
        default: return true
        }
    }

    /// Reads the list again and returns once it answered (listed or failed), or after `bound`:
    /// the page's automatic retry waits on this, so a moment of "finding" is not a recovery.
    public func refreshUntilAnswered(within bound: Duration = .seconds(30)) async {
        await refresh()
        // A first start loads this phone's identity in its own task: wait for it too.
        await startTask?.value
        guard discovery == .finding else { return }
        // The bound: a list that never answers still lets the next retry run.
        await BoundedWait(bound).run { @MainActor [weak self] in
            // No strong reference across the wait: a service torn down meanwhile goes away.
            await BoundedWait.observing { self?.discovery == .finding }
        }
    }

    private func attach(_ hub: DeviceHub) {
        self.hub = hub
        // What this device is (PROTOCOL.md, Device kind), so the Macs list it as an iPhone or an iPad.
        hub.deviceKind = Self.deviceKind(idiom: UIDevice.current.userInterfaceIdiom)
        hub.onSessionPush = { [weak self] push in self?.route(push) }
    }

    /// The device-hub kind (PROTOCOL.md, Device kind) of a device with this idiom: an iPad says
    /// `ipad`, anything else that runs this app `iphone`.
    nonisolated static func deviceKind(idiom: UIUserInterfaceIdiom) -> String {
        idiom == .pad ? "ipad" : "iphone"
    }

    static func status(of status: DeviceHub.Status) -> Status {
        switch status {
        case .idle: .idle
        case .starting: .starting
        case .ready: .ready
        case let .failed(message): .failed(message)
        }
    }

    // MARK: Sessions

    /// The viewer to show full screen: one past asking the hub (see `ScreenSharingViewer.shown`).
    public var viewerOnScreen: ScreenSharingViewer? {
        guard let viewer, viewer.shown else { return nil }
        return viewer
    }

    /// A tap on a Mac drawn from the last read list, before this showing's list was read: it
    /// goes through (connects, or says why not) once the list is read.
    public struct PendingSelection: Equatable, Sendable {
        public var hostID: String
        public var hostName: String
        public var scope: SessionScope
    }

    /// The tap waiting for the list (nil: none). Its row shows it is connecting.
    public private(set) var pendingSelection: PendingSelection?
    /// The last screen link's Mac (lowercased id) and its `cmux.rd/1` session: its next connect streams so.
    @ObservationIgnored private var linkRd: (hostID: String, target: MacScreenRdTarget)?

    /// The list changed or was read: keep it for the next showing and carry out a tap made on a
    /// Mac from the last list. A Mac gone from the read list says so.
    public func listChanged() {
        guard discovery == .listed else {
            // The list can't be read: the page says why, and a waiting tap does not go through later.
            if case .failed = discovery { pendingSelection = nil }
            return
        }
        let listed = macs
        preferences.rememberMacs(listed, for: configuration.accountID)
        shareListed(listed)
        guard let pending = pendingSelection else { return }
        pendingSelection = nil
        if let mac = Self.linked(pending.hostID, in: listed) {
            relink(pending.hostID, to: mac)
            select(mac, scope: pending.scope)
        } else {
            alert = ScreenSharingMacAlert(hostID: pending.hostID, hostName: pending.hostName, refusal: .notFound,
                                          requested: pending.scope)
        }
    }

    /// A tap on a Mac in the list: connect, or say in the alert why it can't be shared.
    public func select(_ mac: HubDevice, scope: SessionScope? = nil) {
        let scope = scope ?? preferences.defaultScope
        if discovery == .finding, preferences.lastMacs(for: configuration.accountID).contains(where: { $0.id == mac.id }) {
            // A Mac drawn from the last read list: its state may be old, so the tap waits for this list.
            pendingSelection = PendingSelection(hostID: mac.id, hostName: mac.name, scope: scope)
            return
        }
        pendingSelection = nil
        if let refusal = unavailability(of: mac) {
            // One thing at a time: a request still waiting for the hub ends, so it can't go full
            // screen under the alert.
            leaveUnshownRequest()
            alert = ScreenSharingMacAlert(hostID: mac.id, hostName: mac.name, refusal: refusal, requested: scope)
        } else {
            connect(to: mac, scope: scope)
        }
    }

    /// A screen link (`cmux://mac-screen?device=…`): the device `id` connects with `scope` once the
    /// account's list is read; a device the list doesn't hold says so (the not-found alert), and
    /// one that can't be shared now says why, as a tap on it in the list would. `name` (the link's
    /// label) only names the alert until the list does. The session streams over `cmux.rd/1`
    /// (the joined Mac's share host refuses WebRTC), on `display` (a `CGDirectDisplayID`; nil:
    /// the main display), with control only when `scope` is `.full`.
    public func open(deviceID id: String, name: String?, scope: SessionScope, display: String? = nil) {
        let id = id.lowercased()
        linkRd = (id, MacScreenRdTarget(displayID: display.flatMap { UInt32($0) }, control: scope == .full))
        let listedName = Self.linked(id, in: discovery == .listed ? macs : preferences.lastMacs(for: configuration.accountID))?.name
        let hostName = listedName ?? name ?? String(localized: "That Mac")
        guard discovery == .listed else {
            leaveUnshownRequest()
            pendingSelection = PendingSelection(hostID: id, hostName: hostName, scope: scope)
            return
        }
        if let mac = Self.linked(id, in: macs) {
            relink(id, to: mac)
            select(mac, scope: scope)
        } else {
            leaveUnshownRequest()
            alert = ScreenSharingMacAlert(hostID: id, hostName: hostName, refusal: .notFound, requested: scope)
        }
    }

    /// The device a screen link names: its id, any case. DEBUG builds also take its name (any
    /// case): a test that started a host knows the name it gave it, not the id the hub made.
    nonisolated static func linked(_ text: String, in devices: [HubDevice]) -> HubDevice? {
        let text = text.lowercased()
        if let device = devices.first(where: { $0.id.lowercased() == text }) { return device }
        #if DEBUG
        return devices.first { $0.name.lowercased() == text }
        #else
        return nil
        #endif
    }

    /// The link named `text` resolved to `mac`: its `cmux.rd/1` session goes with the Mac's id.
    private func relink(_ text: String, to mac: HubDevice) {
        guard let link = linkRd, link.hostID == text.lowercased() else { return }
        linkRd = (mac.id.lowercased(), link.target)
    }

    /// An alert's action for the listed Mac `id` (a Mac gone from the list since does nothing).
    func select(_ id: String, scope: SessionScope) {
        guard let mac = macs.first(where: { $0.id == id }) else { return }
        select(mac, scope: scope)
    }

    /// Check Again: reads the list again, then connects if the Mac can be shared now, or says
    /// why it still can't. Nothing when a request for that Mac already started meanwhile.
    /// Cancelled (the page went away) while the list is read: nothing happens after.
    func checkAgain(_ id: String, scope: SessionScope) async {
        await refresh()
        guard !Task.isCancelled, viewer?.hostID != id else { return }
        select(id, scope: scope)
    }

    /// The page went away while a request still waited for the hub's first answer: nothing
    /// would show it, so it ends here instead of going live off screen.
    public func leaveUnshownRequest() {
        pendingSelection = nil
        guard let viewer, !viewer.shown else { return }
        dismissViewer()
    }

    /// Shows `mac`: over its link when Mac Screen over Link is on and the Mac streams its screen
    /// there (`mac-display-v1`), else asks the hub for a session and puts its viewer on screen.
    @discardableResult
    public func connect(to mac: HubDevice, scope: SessionScope) -> ScreenSharingViewer? {
        if showOverLink(mac, scope: scope) { return nil }
        return connectOverHub(to: mac, scope: scope)
    }

    /// The link path (`d~0` on the paired Mac's link, view only); false leaves `mac` to the hub.
    private func showOverLink(_ mac: HubDevice, scope: SessionScope) -> Bool {
        if let current = linkViewer, current.hostID == mac.id, current.failure == nil { return true }
        guard let macID = ScreenSharingLinkRoute.linkMac(named: mac.name, settingOn: linkSetting(), linked: linkedMacs()) else {
            return false
        }
        let refusals = LinkRefusals()
        guard let stream = openMacDisplay(macID, { code in refusals.viewer?.refused(code) }) else { return false }
        viewer?.close(reason: .viewerDisconnected)
        viewer = nil
        closeLinkViewer()
        let link = ScreenSharingLinkViewer(mac: mac, scope: scope, stream: stream)
        refusals.viewer = link
        link.onFailure = { [weak self] failed in self?.linkFailed(failed) }
        linkViewer = link
        return true
    }

    /// The link stream failed: the same Mac goes to the WebRTC path, as if the setting were off.
    func linkFailed(_ failed: ScreenSharingLinkViewer) {
        guard linkViewer === failed else { return }
        closeLinkViewer()
        connectOverHub(to: failed.mac, scope: failed.scope)
    }

    private func closeLinkViewer() {
        linkViewer?.close()
        linkViewer = nil
    }

    /// Asks `mac` for a session on the device hub and puts its viewer on screen.
    @discardableResult
    func connectOverHub(to mac: HubDevice, scope: SessionScope) -> ScreenSharingViewer? {
        guard let hub else { return nil }
        closeLinkViewer()
        let viewer: ScreenSharingViewer
        if let current = self.viewer, current.hostID == mac.id {
            viewer = current
        } else {
            self.viewer?.close(reason: .viewerDisconnected)
            viewer = ScreenSharingViewer(hostID: mac.id, hostName: mac.name, hostPlatform: mac.platform, hub: hub,
                                         preferences: preferences)
            viewer.sessionLeft = { [weak self] id in self?.abandoned.insert(id) }
            viewer.refusedBeforeShown = { [weak self, weak viewer] refusal, requested in
                guard let self, let viewer, self.viewer === viewer else { return }
                // A refused request has no session and nothing running: it only leaves the list.
                self.viewer = nil
                alert = ScreenSharingMacAlert(hostID: viewer.hostID, hostName: viewer.hostName, refusal: refusal, requested: requested)
            }
            prepareViewer(viewer)
            self.viewer = viewer
        }
        if let link = linkRd, link.hostID == mac.id.lowercased() {
            linkRd = nil
            viewer.rd = link.target
        }
        viewer.request(scope)
        return viewer
    }

    /// The viewer went away (closed by the person): the session ends on both sides.
    public func dismissViewer() {
        viewer?.close(reason: .viewerDisconnected)
        viewer = nil
        closeLinkViewer()
    }

    /// What shows full screen: a Mac's screen over its link, else the hub's viewer once shown.
    var screenOnScreen: ScreenSharingScreen? {
        if let linkViewer { return .link(linkViewer) }
        return viewerOnScreen.map { .hub($0) }
    }

    /// A `session.*` push: the viewer on screen takes the ones about its session.
    func route(_ push: DeviceHubPush) {
        guard let viewer else { return }
        switch push {
        case let .sessionTicket(ticket) where !abandoned.contains(ticket.sessionId) && viewer.accepts(ticket):
            viewer.accept(ticket)
        case let .sessionDenied(id) where viewer.sessionID == id: viewer.denied()
        case let .sessionRevoked(id, reason) where viewer.sessionID == id: viewer.ended(reason: reason)
        case let .sessionEnded(id, reason) where viewer.sessionID == id: viewer.ended(reason: reason)
        // The Mac's own reason, arriving after its stream already dropped here, replaces "failed".
        case let .sessionRevoked(id, reason) where viewer.droppedSessionID == id,
             let .sessionEnded(id, reason) where viewer.droppedSessionID == id:
            viewer.droppedReason(reason)
        case let .sessionDenied(id) where viewer.sessionID == nil: viewer.earlyPush(sessionID: id, denied: true, reason: nil)
        case let .sessionRevoked(id, reason) where viewer.sessionID == nil,
             let .sessionEnded(id, reason) where viewer.sessionID == nil:
            viewer.earlyPush(sessionID: id, denied: false, reason: reason)
        default: break
        }
    }
}

/// Why a tapped Mac can't be shared, as a native alert over the list.
public struct ScreenSharingMacAlert: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let hostID: String
    public let hostName: String
    public let refusal: ScreenSharingRefusal
    /// The scope the tap asked for (Check Again and Try Again ask for it again).
    public let requested: SessionScope
}

extension HubDevice {
    /// Sharing and online first, then online, then the rest.
    fileprivate var rank: Int { macScreenShared && online ? 0 : online ? 1 : 2 }
}
/// Carries the link stream's refusals (they arrive from its sink) to the viewer made after it opened.
@MainActor
private final class LinkRefusals {
    weak var viewer: ScreenSharingLinkViewer?
}
#endif
