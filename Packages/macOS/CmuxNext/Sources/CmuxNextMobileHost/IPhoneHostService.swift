public import AppKit
import CMUXAuthCore
public import CmuxNextAgentPane
public import CmuxNextCompat
public import CmuxNextDesign
import CmuxNextDaemon
import CmuxNextKeepAwake
import CmuxNextWakeups
public import CmuxNextMobile
public import Foundation
public import Observation
import os

/// Settings > Mobile: runs the bundled `cmux-mobile-host` (the cmux iPhone host,
/// cmux-next-ios/PROTOCOL.md) while `mobile.allowIPhoneConnections` (cmux.json) is on
/// and an account is signed in, so the phone app reaches this Mac's own
/// daemon and acpmux with no separate host to start. ``MobileHostSupervisor``
/// owns the process; this model follows the toggle and the account and
/// projects the state for the Settings page.
@MainActor @Observable
public final class IPhoneHostService {
    /// The signed-in account hostd registers under.
    public struct Account: Equatable, Sendable {
        /// The Stack user id (JWT `sub`).
        public var userID: String
        /// The Stack team, or `personal-<userId>`.
        public var teamID: String
        /// The team's name; nil for the personal space.
        public var teamName: String?
        /// The account's email, shown as "Registered as <email>" (phones sign in with the same one).
        public var email: String?

        public init(userID: String, teamID: String, teamName: String?, email: String?) {
            self.userID = userID
            self.teamID = teamID
            self.teamName = teamName
            self.email = email
        }
    }

    /// What the service needs from the app; ``wire(auth:daemon:acpmuxHost:settings:bundleID:computerName:processEnvironment:)`` sets it.
    struct Dependencies {
        /// The bundled hostd (`Contents/Resources/bin/cmux-mobile-host`), nil when this build has none.
        var executable: URL?
        /// The mobile service.
        var baseURL: URL
        var stackProjectID: String
        /// The build's cloud data space (``CloudConfiguration/buildSpace``): a tagged dev build's goes to hostd; a
        /// misconfigured dev build starts no hostd and lists no phones (``CMUXBuildSpaceError``).
        var buildSpace: CMUXBuildSpaceState
        /// Per-bundle state (device id, hostd log).
        var stateDirectory: URL
        /// The name this Mac's identity key is kept under in the Keychain
        /// (``MobileHostPairedStore/sealName(bundleID:storageNamespace:adHocCode:)`` without the code): the
        /// bundle id, and a dev build's Cloud backend namespace with it. A re-signed build that may not read
        /// it keeps its key in the state folder's file instead (``MobileHostMacIdentityStore``).
        var keychainName: String?
        /// The name the paired list is sealed under: ``keychainName``, and an ad hoc build's own code with
        /// it, so each ad hoc build reads the seal it made (``MobileHostPairedStore/sealName(bundleID:storageNamespace:adHocCode:)``).
        var pairingSealName: String?
        var accessToken: @Sendable (_ forceRefresh: Bool) async throws -> String
        /// The app's own cmux-tui daemon socket.
        var daemonSocket: @MainActor () async throws -> String
        /// The daemon before its first connection (a cold launch): the socket hostd starts on at once, and what
        /// phones hear meanwhile (``IPhoneHostDaemonColdStart``). Read in Observation: it follows the daemon.
        var daemonColdStart: @MainActor () -> IPhoneHostDaemonColdStart = { IPhoneHostDaemonColdStart() }
        /// The app's acpmux WebSocket, starting acpmux when needed.
        var acpmux: @Sendable () async -> (url: URL, token: String)?
        /// Folders the phone may preview files from (the chat roots).
        var fileRoots: @MainActor () -> [String]
        /// The workspaces this Mac's daemon lists now: a phone may start agent chats in their tabs' folders
        /// (``MobileHostWorkspaceFolders``, ``MobileHostApproverSync/updateWorkspaceRoots(_:)``).
        var workspaces: @MainActor @Sendable () -> [WorkspaceModel] = { [] }
        /// This Mac's agent tab host (`install:<id>`), for agent tabs a phone creates.
        var agentTabHost: @MainActor () -> String? = { nil }
        /// The agent and model this Mac's New Tab page picked last (``NewChatPicks``):
        /// a phone's New Agent Chat starts there (``MobileHostApproverSync/updateNewChatPicks(_:)``).
        var newChatPicks: @MainActor @Sendable () -> NewChatPicks = { NewChatPicks() }
        var computerName: @Sendable () async -> String
        /// The app's acpmux, for the phones' approval keys; nil without agents.
        var acpmuxEnvironment: AcpmuxEnvironment?
        /// The app's browser hosts for the phone's streamed browser tabs; nil when this build has none.
        var browserHosts: (any MobileHostBrowserHosting)?
        /// The app's simulator surface sources for the phone's streamed phone tabs; nil when it cannot stream simulators.
        var surfaceHosts: (any MobileHostSurfaceHosting)?
        /// Reads a Mac browser tab's cookies and site storage for Open on iPhone; nil when this build cannot.
        var siteData: (@Sendable (MobileHostSiteDataRequest) async throws -> MobileHostSiteData)?
        /// Starting cmux from a phone: the standby folder and the login item (``IPhoneHostStandby``).
        var standby = IPhoneHostStandby.Setup()
        var cloudLinks: @Sendable () async -> MobileHostCloudLinks = { MobileHostCloudLinks() }
        /// Test-only (DEBUG): phones this tagged test instance trusts without the prompt.
        var pairingSeed: IPhonePairingSeed?
        /// DEBUG tagged dev builds only: this tag's own iPhone app pairs without the prompt
        /// (``IPhoneDevAutoApprove``); nil in Release, other builds and `--approve-first` launches.
        var devAutoApprove: IPhoneDevAutoApprove?
        /// `mobile.autoApprovePhones` (off by default, the person's own switch): a phone signed in to
        /// this Mac's account pairs without the prompt. Read at each request.
        var autoApprovePhones: @MainActor () -> Bool = { false }
        /// This build's dev tag (any configuration; nil unless a tagged dev build): another tag's
        /// dev iPhone app asks quietly (``IPhoneDevAutoApprove/asksQuietly(_:macDevTag:)``).
        var macDevTag: String?
        /// This app's own Chief owner: its session (from the app's `ChiefHome`, always known)
        /// and its socket once connected. hostd's `chief` service dials it; without it hostd
        /// guesses `~/.cmux/chief/default`, which is not a DEV or tagged build's Chief.
        var chief: (@MainActor () async -> ChiefPlacement?)?
        /// Tests only: reads this Mac's identity key in place of the Keychain store
        /// (``MobileHostMacIdentityStore/loadOrCreate(fileStoreOnRefusal:)``). Nil in the app.
        var macIdentity: (@Sendable (_ fileStoreOnRefusal: Bool) throws -> MobileHostMacIdentity)?
    }

    /// Where this app's Chief owner listens (``Dependencies/chief``).
    public struct ChiefPlacement: Equatable, Sendable {
        /// `ChiefHome.session` of the app's Chief home.
        public var session: String
        /// The owner's socket, once the app is connected to it.
        public var socket: String?

        public init(session: String, socket: String?) {
            self.session = session
            self.socket = socket
        }
    }

    /// `mobile.allowIPhoneConnections`, as the settings file has it.
    private(set) var allowed = false
    /// Host-owned per-chat Remote Control policy. These are observed from the Rust host's replayable
    /// supervisor state; the App never reads or writes the policy file itself.
    private(set) var sessionExposureConfigured = false
    private(set) var exposedSessionIDs: Set<String> = []
    private(set) var blockedSessionIDs: Set<String> = []
    private(set) var sessionExposureAvailable = false
    private(set) var sessionExposureKnown = false
    private(set) var sessionExposureRevision = 0
    /// Session Info's Remote Control switch every chat page shows (the App gives it to each page's model).
    public let remoteControl = AgentPaneRemoteControl()
    /// The service is wired and this build bundles hostd, so this Mac can serve cmux on iPhone
    /// (Session Info's Remote Control row shows only then). Observed: set once by `wire`.
    public internal(set) var servesPhones = false
    private(set) var account: Account?
    private(set) var state = MobileHostState()
    /// The account's phones on the mobile service (Settings > Mobile's list with Remove).
    private(set) var knownPhones: [MobileHostKnownPhone] = []
    /// The setting has been read once (``allowed`` false before that is not "off").
    @ObservationIgnored private(set) var allowedRead = false
    /// Why the last list read or removal failed, shown under the list; nil when it worked.
    private(set) var phonesError: String?
    /// The phones the signed-in user allowed on this Mac (cmux-next-ios verify/phone-approvals.md).
    /// Settings > Mobile marks them; Remove (or ``revokePhone(id:)``) forgets one.
    internal(set) var paired: MobileHostPairedDevices? { didSet { updateKeepAwake() } }
    public let pairedStore: MobileHostPairedStore
    /// The app's one guard of the Keychain UI switch (this Mac's identity key).
    private let loginKeychain: LoginKeychain
    /// The owner removed this Mac from the account's devices (from a phone or the API).
    /// hostd stays stopped until the person allows iPhone connections again: Allow Again,
    /// the setting off and on, or signing in again. Then it registers as a new device.
    public private(set) var removed = false
    @ObservationIgnored private var signedOutSinceRemoval = false
    @ObservationIgnored var dependencies: Dependencies? {
        didSet {
            if let directory = dependencies?.stateDirectory { configurePairedFile(directory) }
        }
    }
    /// The paired list's one file for the state directory (``MobileHostPairedStore/configure(directory:lastQuitCutOff:cutOffSettled:)``):
    /// its queue keeps every transport's reads and saves in order.
    @ObservationIgnored var pairedFile: MobileHostPairedDevicesFile?
    /// The app's record of the state files the last quit cut off (set by the app before `wire`): asked,
    /// off the main thread on the paired file's queue, whether it names the paired file, and told when
    /// that fact is safe without it.
    @ObservationIgnored public var pairedQuitRecord: AgentPaneStateLoss?
    /// That file for a quit deadline's end, on its own thread: a save it cuts off is marked.
    @ObservationIgnored public let pairedQuitWatch = MobileHostPairedQuitWatch()
    @ObservationIgnored private var listing: Task<Void, Never>?
    @ObservationIgnored let supervisor = MobileHostSupervisor()
    /// Pairing requests waiting for the person, and the anti-flood state (Settings > Mobile lists them).
    /// hostd hears every change of the waiting set (`pair_asking`): only those phones say "Approve
    /// this iPhone"; a phone this app lets in by itself (its list still loading, the dev auto-approve,
    /// Approve Phone Requests Automatically) is only held, so it never asks its person for nothing.
    internal(set) var prompts = MobileHostPairPrompts() {
        didSet {
            if prompts.pending != oldValue.pending { supervisor.setPairAsking(prompts.pending) }
        }
    }
    /// Pair requests that came before the paired list was in, answered once it is (``MobileHostHeldPairRequests``).
    @ObservationIgnored var heldPairRequests = MobileHostHeldPairRequests()
    /// The open "Allow … to connect?" dialog: its dialog id and the request it shows.
    @ObservationIgnored var pairDialog: (id: Int, request: MobileHostPairRequest)?
    /// The banner and Dock bounce that tell the person about a request while cmux is not in front.
    @ObservationIgnored public var pairNotices: IPhonePairNotices?
    /// The Dock bounce of the waiting requests, cancelled once they are answered.
    @ObservationIgnored var attentionRequest: Int?
    /// The frontmost cmux main window, which the pairing prompt attaches to as a sheet.
    @ObservationIgnored public var pairWindow: (@MainActor () -> NSWindow?)?
    /// Observers that show a waiting prompt once a cmux window is on screen.
    @ObservationIgnored var pairWindowWatch: [any NSObjectProtocol] = []
    @ObservationIgnored var approverSync: MobileHostApproverSync?
    /// The folders acpmux gets (``followWorkspaceFolders()``).
    @ObservationIgnored private let folders = MobileHostWorkspaceFolders()
    @ObservationIgnored private var followingPicks: Task<Void, Never>?
    @ObservationIgnored private var followingBrowserWorkspaceSource: Task<Void, Never>?
    /// This Mac's theme and wallpaper for the phones (`followAppearance(of:)`).
    @ObservationIgnored var followingAppearance: Task<Void, Never>?
    @ObservationIgnored private var pairingWatch: Task<Void, Never>?
    /// App-lifetime sleep and wake observers (``IPhoneHostOffline/observePower(_:_:)``); released on stop or deinit.
    @ObservationIgnored private var powerObservers: [MainActorObservation] = []
    /// The one reconcile in flight; each waits for the previous one.
    @ObservationIgnored private var applying: Task<Void, Never>?
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var followingAccount: Task<Void, Never>?
    /// Follows the person's site-data hand-off and folder access switches; cancelled when the app stops.
    @ObservationIgnored var followingSwitches: Task<Void, Never>?
    /// Starting cmux from a phone and the phone-link keep-awake (`mobile.startFromPhone`, `phone.keepAwakeWhileConnected`).
    let standby = IPhoneHostStandby()
    /// The user and team hostd runs for now (the toggle on); a name or email change does not restart it.
    @ObservationIgnored var running: String?
    /// Counts the starts ``reconcile()`` makes: a start lets the Mac sleep only while no newer one has
    /// begun since. The account key alone cannot tell (off and on again, or A to B to A, gives the
    /// same key back), so an older start that finishes late would end the hold a newer one set
    /// (review of #36149).
    @ObservationIgnored private var reconcileGeneration = 0
    /// Where this host holds off idle sleep while phones can reach it; tests record it instead.
    @ObservationIgnored var setKeepAwake: @MainActor (Bool) -> Void = { KeepAwakeService.shared.setIPhoneServing($0) }
    /// The last start stopped without serving (blocked socket, build space, Keychain wait): no hold until the next start.
    @ObservationIgnored var hostIdle = false
    @ObservationIgnored var followingAutoApprove: Task<Void, Never>?
    /// Follows the daemon's cold start for hostd (``followDaemonColdStart()``); cancelled when the app stops.
    @ObservationIgnored var followingDaemon: Task<Void, Never>?
    /// The socket hostd started on before the daemon answered (``IPhoneHostDaemonColdStart/socket``), checked
    /// once it does; nil when hostd started on the connected daemon's own.
    @ObservationIgnored var hostSocket: String?
    /// Counts the reads of the daemon's state sent to hostd (``sendDaemonReadiness()``).
    @ObservationIgnored var daemonReadinessSerial: UInt64 = 0
    /// The next try at this Mac's identity key after the Keychain refused the read, and how many
    /// were refused in a row (``MobileHostMacIdentityStore/loadOrCreate(fileStoreOnRefusal:)``).
    @ObservationIgnored private var identityRetry: Task<Void, Never>?
    @ObservationIgnored private var identityRefusals = 0
    /// The spacing of those tries (1 s doubling to 30 s), and the clock it waits on (tests inject their own).
    @ObservationIgnored private var identityBackoff = Backoff(initial: .seconds(1), maximum: .seconds(30))
    @ObservationIgnored var identityRetryClock: any Clock<Duration> = ContinuousClock()
    /// The spacing of tries while cmux-tui's socket is not there yet (1 s doubling to 30 s), on the same clock.
    @ObservationIgnored private var daemonBackoff = Backoff(initial: .seconds(1), maximum: .seconds(30))
    /// The account and team those refusals were counted for: another one starts from zero.
    @ObservationIgnored private var identityRefusalsKey: String?
    /// Device ids renewed in this launch because the service said another account owns them, by
    /// account: a fresh UUID is never anyone's, so more than ``deviceIDRenewalLimit`` means something
    /// else is wrong, and the host stops with that phase instead of renewing forever. Turning
    /// connections off and on starts the count again.
    @ObservationIgnored private var deviceIDRenewals: [String: Int] = [:]
    static let deviceIDRenewalLimit = 2
    /// The signed-in account's device id once read (off the main actor), so the paired list's pushes
    /// never touch the disk on the main thread. Nil until read, and after it is forgotten.
    @ObservationIgnored var resolvedDevice: (owner: String, id: String)?
    /// Refused reads in a row after which a DEV build uses the file store, as before (about a minute of
    /// tries): a rebuilt or re-signed DEV app may never read the item an earlier signature made. A
    /// Release build (nightly, stable) is always signed the same way, so a refusal there is a locked
    /// or busy Keychain: it waits for it however long, and never makes a second identity.
    static let identityRefusalsBeforeFileKey = 6
    #if DEBUG
    static let mayUseFileStoreOnRefusal = true
    #else
    static let mayUseFileStoreOnRefusal = false
    #endif
    @ObservationIgnored let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.iphone")

    /// A host that runs nothing until it is wired and an account with the setting on arrives.
    /// `appearance`: the scope whose theme and wallpaper the phones get (the app's; ask-87d30da8e5); `workspace`: where the Mac's sleep and wake are posted.
    public init(loginKeychain: LoginKeychain, pairedStore: MobileHostPairedStore? = nil, appearance: ThemeScope? = nil, workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.loginKeychain = loginKeychain
        let pairedStore = pairedStore ?? MobileHostPairedStore(loginKeychain: loginKeychain)
        self.pairedStore = pairedStore
        pairedStore.observe { [weak self] _ in
            // task-owner: one main-actor update per serialized list change
            Task { @MainActor [weak self] in
                guard let self else { return }
                paired = self.pairedStore.current
                pushPaired()
                answerHeldPairRequests()
            }
        }
        powerObservers = IPhoneHostOffline.observePower(workspace) { [weak self] asleep in
            guard let self, allowed, account != nil, !removed else { return }
            let supervisor = supervisor
            // task-owner: one control line per sleep or wake; a sleep's answer waits at most MobileHostSupervisor.offlineWait.
            Task { if asleep { await supervisor.goingOffline(.sleep) } else { await supervisor.networkChanged() } }
        }
        let states = supervisor.states
        // task-owner: lives as long as the app; follows the supervisor's state stream
        watching = Task { [weak self] in
            for await next in states {
                guard let self else { return }
                let before = self.state
                self.state = next
                sessionExposureConfigured = next.sessionExposureConfigured
                exposedSessionIDs = next.exposedSessionIDs
                blockedSessionIDs = next.blockedSessionIDs
                sessionExposureAvailable = next.sessionExposureAvailable
                sessionExposureKnown = next.sessionExposureKnown
                if next.sessionExposureKnown != before.sessionExposureKnown
                    || next.sessionExposureConfigured != before.sessionExposureConfigured
                    || next.exposedSessionIDs != before.exposedSessionIDs
                    || next.blockedSessionIDs != before.blockedSessionIDs
                    || next.sessionExposureAvailable != before.sessionExposureAvailable {
                    sessionExposureRevision &+= 1
                }
                if next.phones.isEmpty != before.phones.isEmpty { self.standby.phoneLinksChanged(linked: !next.phones.isEmpty) }
                if next.phase == .removed, before.phase != .removed { self.recordRemoval() }
                if next.phase == .deviceIDTaken, before.phase != .deviceIDTaken { self.renewDeviceID() }
                // The list follows what hostd reports: online, and each phone that comes or goes.
                if next.phase == .online, before.phase != .online || before.phones.map(\.sessionID) != next.phones.map(\.sessionID) {
                    self.refreshPhones()
                }
            }
        }
        let pairing = supervisor.pairing
        // task-owner: lives as long as the app; answers hostd's pairing requests in order
        pairingWatch = Task { [weak self] in
            for await event in pairing {
                self?.pairingEvent(event)
            }
        }
        if let appearance { followAppearance(of: appearance) }
    }

    /// The app Feed's open requests for the phones (#33818), from `user`'s feed: handed to hostd,
    /// which serves and pushes them (`needs_you.rs`). One hop to the supervisor; it keeps the newest
    /// set for that account's hostd only.
    public func setNeedsYou(_ requests: [MobileHostNeedsYouRequest], user: String) async {
        await supervisor.setNeedsYou(requests, user: user)
    }

    /// This Mac's theme and wallpaper for the phones (ask-87d30da8e5): handed to hostd, which
    /// serves it (`appearance.rs`). One hop to the supervisor; it keeps the newest for each hostd.
    public func setAppearance(_ appearance: MobileHostAppearance) async {
        await supervisor.setAppearance(appearance)
    }

    /// The feed's account changed or signed out: the kept set is forgotten, so no hostd gets it.
    public func clearNeedsYou() async {
        await supervisor.clearNeedsYou()
    }

    /// Reads the account's phones from the mobile service (latest read wins).
    public func refreshPhones() {
        listing?.cancel()
        guard allowed, account != nil, let dependencies else {
            knownPhones = []
            // Connections turned off: no phone holds a credential and their records end
            // (`pushListedPhones`).
            phonesError = nil
            return pushListedPhones()
        }
        // Every paired phone's credential goes now, not after the list below: a failed or slow
        // read must not leave a phone a stranger to acpmux (T45).
        pushListedPhones()
        let directory = MobileHostDeviceDirectory(baseURL: dependencies.baseURL, buildSpace: dependencies.buildSpace)
        // task-owner: stored in `listing`; a newer read cancels it
        listing = Task { [weak self] in
            do {
                let phones = try await directory.phones(token: dependencies.accessToken(false))
                guard !Task.isCancelled else { return }
                self?.knownPhones = phones
                self?.phonesError = nil
                self?.pushListedPhones()
            } catch {
                guard !Task.isCancelled else { return }
                self?.phonesError = IPhoneHostStrings.listFailed
            }
        }
    }

    /// Removes `id`'s phone on the mobile service (all its device ids), ends its live links in
    /// hostd, and re-reads the list. A phone still signed in to the account registers again
    /// when it next connects.
    public func removePhone(id: String) async {
        if id.hasPrefix("iroh:") {
            pairedStore.forget(id: String(id.dropFirst(5)), transport: .iroh)
            phonesError = nil
            return
        }
        guard let dependencies, let phone = knownPhones.first(where: { $0.id == id || $0.owns(id) }) else { return }
        do {
            try await MobileHostDeviceDirectory(baseURL: dependencies.baseURL, buildSpace: dependencies.buildSpace).remove(phone, token: dependencies.accessToken(false))
            await supervisor.drop(phoneDeviceIDs: phone.deviceIDs)
            // Its pairing goes too: its links and Face ID approvals stop at once.
            for deviceID in phone.deviceIDs { revokePhone(id: deviceID) }
            knownPhones.removeAll { $0.id == phone.id }
            phonesError = nil
            pushListedPhones()
        } catch {
            logger.error("iPhone removal failed: \(String(describing: error), privacy: .public)")
            phonesError = IPhoneHostStrings.removeFailed
        }
        refreshPhones()
    }

    /// The account changed (sign-in, sign-out, team switch).
    public func accountChanged(_ account: Account?) {
        guard account != self.account else { return }
        let signedOut = account == nil && self.account != nil
        // Signing out after a removal and signing in again allows connections again. (A
        // relaunch restores the session without a sign-out, so the removal holds.)
        if removed, account == nil { signedOutSinceRemoval = true }
        if account != nil, signedOutSinceRemoval {
            signedOutSinceRemoval = false
            clearRemoval()
        }
        self.account = account
        loadPaired(signedOut: signedOut)
        reconcile()
        refreshPhones()
    }

    /// Follows the setting: every writer (the Settings page, `cmux settings`, an
    /// edit of cmux.json) reaches the host through the settings file.
    func follow(allowed read: @escaping @MainActor @Sendable () -> Bool) {
        following?.cancel()
        // task-owner: lives as long as the app; re-reads the setting on each settings change
        following = Task { [weak self] in
            for await value in ObservationStream(read) {
                self?.setAllowed(value)
            }
        }
    }

    /// Hands acpmux the folders of this Mac's workspaces while iPhone connections are allowed
    /// for a signed-in account (none otherwise), so a phone's agent chat starts there.
    func followWorkspaceFolders() {
        folders.follow({ [weak self] in
            guard let self, allowed, account != nil else { return nil }
            return dependencies?.workspaces() ?? []
        }, send: { [weak self] folders in
            guard let self else { return }
            if approverSync == nil, !folders.isEmpty, let environment = dependencies?.acpmuxEnvironment {
                approverSync = makeApproverSync(environment)
            }
            approverSync?.updateWorkspaceRoots(folders)
        })
    }

    /// Registers this build's daemon while its existing remote-connection setting permits it.
    /// Projection and authorization stay in Rust; this passes only the captured app endpoint.
    func followBrowserWorkspaceSource() {
        followingBrowserWorkspaceSource?.cancel()
        // task-owner: follows the host's account and existing remote-connection setting.
        followingBrowserWorkspaceSource = Task { [weak self] in
            for await enabled in ObservationStream({ [weak self] in
                guard let self else { return false }
                return allowed && account != nil
            }) {
                guard let self else { return }
                guard enabled, let dependencies else {
                    approverSync?.updateBrowserWorkspaceSource(socket: nil, host: nil)
                    continue
                }
                let socket = try? await dependencies.daemonSocket()
                guard !Task.isCancelled, allowed, account != nil else {
                    approverSync?.updateBrowserWorkspaceSource(socket: nil, host: nil)
                    continue
                }
                if approverSync == nil, let environment = dependencies.acpmuxEnvironment {
                    approverSync = makeApproverSync(environment)
                }
                approverSync?.updateBrowserWorkspaceSource(socket: socket, host: dependencies.agentTabHost())
            }
        }
    }

    /// Hands acpmux the agent and model this Mac's New Tab page picked last while iPhone
    /// connections are allowed for a signed-in account, so a phone's New Agent Chat starts
    /// where this Mac's does (the Mac keeps them locally: `newTab.lastAgent`, `newTab.lastPicks`).
    func followNewChatPicks() {
        followingPicks?.cancel()
        // task-owner: lives as long as the app; re-reads the picks on each remembered pick
        followingPicks = Task { [weak self] in
            for await picks in ObservationStream({ [weak self] () -> NewChatPicks? in
                guard let self, allowed, account != nil else { return nil }
                return dependencies?.newChatPicks()
            }) {
                guard let self else { return }
                guard let picks, !picks.isEmpty else {
                    // Off, signed out or nothing picked: acpmux forgets what it holds.
                    approverSync?.updateNewChatPicks(nil)
                    continue
                }
                if approverSync == nil, let environment = dependencies?.acpmuxEnvironment {
                    approverSync = makeApproverSync(environment)
                }
                approverSync?.updateNewChatPicks(picks.params)
            }
        }
    }

    /// Follows the signed-in account (sign-in, sign-out, a user or team switch).
    func followAccount(_ read: @escaping @MainActor @Sendable () -> Account?) {
        followingAccount?.cancel()
        // task-owner: lives as long as the app; re-reads the account on each auth change
        followingAccount = Task { [weak self] in
            for await account in ObservationStream(read) {
                self?.accountChanged(account)
            }
        }
    }

    /// hostd reported the removal: remember it (across relaunches) and forget the device id.
    private func recordRemoval() {
        if let dependencies, let key = running, let owner = IPhoneHostOffline.owner(of: key),
           let stopped = state.stoppedDevice, stopped.owner != owner {
            // An older account's hostd, still running after a switch, was removed: that account's id
            // goes (only that exact id), and this account's own start and keep-awake carry on.
            let identity = MobileHostDeviceIdentity(directory: dependencies.stateDirectory, owner: stopped.owner)
            // task-owner: one file removal off the main actor
            Task.detached(priority: .utility) { identity.forget(ifID: stopped.deviceID) }
            return
        }
        removed = true
        setKeepAwake(false)
        guard let dependencies, let key = running, let owner = IPhoneHostOffline.owner(of: key) else { return }
        resolvedDevice = nil
        do {
            try MobileHostRemovalMarker(directory: dependencies.stateDirectory)
                .record(account: key, identity: MobileHostDeviceIdentity(directory: dependencies.stateDirectory, owner: owner))
        } catch {
            logger.error("could not record the removal: \(String(describing: error), privacy: .public)")
        }
    }

    /// The service refused this account's device id (another account registered it, say an id an
    /// older build kept for whoever signed in first): forget it and start hostd with a new one.
    private func renewDeviceID() {
        guard let dependencies, let key = running, let owner = IPhoneHostOffline.owner(of: key) else { return }
        // An older account's hostd, still running after a switch, was refused with this account's
        // token: that says nothing about this account's id. This account's own start follows.
        guard let refused = state.stoppedDevice, refused.owner == owner else { return }
        let renewals = deviceIDRenewals[owner, default: 0]
        guard renewals < Self.deviceIDRenewalLimit else {
            logger.error("iPhone host: the service keeps refusing this Mac's device id; stopped")
            let supervisor = supervisor
            // task-owner: one hop to the supervisor actor; the phase stays until the next reconcile
            Task { await supervisor.stop(phase: .unavailable(IPhoneHostStrings.deviceIDTaken)) }
            return
        }
        deviceIDRenewals[owner] = renewals + 1
        logger.notice("iPhone host: another account owns this Mac's device id; registering a new one")
        let identity = MobileHostDeviceIdentity(directory: dependencies.stateDirectory, owner: owner)
        // task-owner: one file removal off the main actor, then the restart for the same key
        Task { [weak self] in
            // Only the id that was refused: one this account made since stays.
            _ = await Task.detached(priority: .medium) { identity.forget(ifID: refused.deviceID) }.value
            guard let self, self.running == key else { return }
            self.resolvedDevice = nil
            self.running = nil
            self.reconcile()
        }
    }

    /// The person allowed iPhone connections again after a removal (Settings > Mobile >
    /// Allow Again): hostd registers this Mac as a new device.
    public func allowAgain() {
        clearRemoval()
        running = nil
        reconcile()
    }

    private func clearRemoval() {
        if let dependencies { MobileHostRemovalMarker(directory: dependencies.stateDirectory).clear() }
        removed = false
    }

    private func setAllowed(_ allowed: Bool) {
        let first = !allowedRead
        allowedRead = true
        guard allowed != self.allowed else {
            // Read off at launch: the phones' records end too (``refreshPhones()``).
            if first { refreshPhones() }
            return
        }
        // Turning the setting on again is the person allowing connections again.
        if allowed, removed { clearRemoval() }
        if allowed { deviceIDRenewals = [:] }
        self.allowed = allowed
        // Turning connections off withdraws the waiting pairing requests and their prompt.
        if !allowed { resetPrompts() }
        reconcile()
        refreshPhones()
    }

    /// The decided quit: phones hear that cmux is not open (bounded by ``MobileHostSupervisor/offlineWait``); ``stop()`` follows.
    public func quitting() async { await supervisor.goingOffline(.quit) }

    /// App quit: hostd ends with the app (closing its stdin ends it too). Called only from
    /// `applicationWillTerminate`; the quit awaited the paired list's saves before it (``pairedSavesDrained()``).
    public func stop() {
        powerObservers = []
        setKeepAwake(false)
        running = nil
        following?.cancel()
        followingAccount?.cancel()
        followingSwitches?.cancel()
        standby.stop()
        applying?.cancel()
        identityRetry?.cancel()
        pairingWatch?.cancel()
        folders.stop()
        followingPicks?.cancel()
        followingBrowserWorkspaceSource?.cancel()
        followingAppearance?.cancel()
        followingAutoApprove?.cancel()
        followingDaemon?.cancel()
        approverSync?.stop()
        quietAttention()
        let supervisor = supervisor
        // task-owner: teardown hop; the supervisor's stop is idempotent
        Task { await supervisor.stop() }
    }

    /// Whether this launch cleared the paired list's seal for a save the last quit cut off.
    public func pairedSealClearedForCutOff() async -> Bool {
        await pairedFile?.sealClearedForCutOff() ?? false
    }

    /// The app's quit: awaits, holding no thread, the paired list's queued saves (a removal's new list
    /// among them), under the quit's deadline.
    public func pairedSavesDrained() async {
        await pairedFile?.drained()
    }

    /// Starts hostd again after a refused identity read for `key`, after the next ``identityBackoff`` wait.
    private func retryIdentity(for key: String?) {
        identityRefusalsKey = key
        identityRefusals += 1
        identityRetry?.cancel()
        // The spacing advances here, on the main actor, so a success meanwhile (its reset) is never undone.
        let delay = identityBackoff.next()
        // task-owner: stored in `identityRetry`; stop() and the next refusal cancel it
        identityRetry = Task { [weak self, clock = identityRetryClock] in
            var wait = Backoff(initial: delay, maximum: delay, jitter: 0)
            // concurrency-allow: Backoff.wait is an async sleep after a failure (a refused Keychain read), not a blocking wait.
            do { try await wait.wait(owner: "iphone-host.identity", clock: clock) } catch { return }
            self?.reconcile()
        }
    }

    /// What `Dependencies.daemonSocket` throws when policy turned cmux-tui's endpoint off: the one
    /// socket failure the start does not wait out.
    public nonisolated struct DaemonSocketBlocked: Error, Sendable {
        public let reason: String
        public init(reason: String) { self.reason = reason }
    }

    /// Starts hostd again after cmux-tui's socket was not there for `key`, after the next
    /// ``daemonBackoff`` wait. Shares the identity retry's slot, so turning connections off or
    /// signing out ends it the same way; it never counts as a refused Keychain read.
    private func retryStart(for key: String?) {
        identityRetry?.cancel()
        let delay = daemonBackoff.next()
        // task-owner: stored in `identityRetry`; stop() and the next reconcile cancel it
        identityRetry = Task { [weak self, clock = identityRetryClock] in
            var wait = Backoff(initial: delay, maximum: delay, jitter: 0)
            // concurrency-allow: Backoff.wait is an async sleep after a failure (no cmux-tui socket yet), not a blocking wait.
            do { try await wait.wait(owner: "iphone-host.daemon", clock: clock) } catch { return }
            guard let self, self.running == nil else { return }
            self.reconcile()
        }
    }

    func reconcile() {
        updateKeepAwake()
        standby.apply()
        let want = allowed ? account : nil
        let key = want.map { "\($0.userID)\u{0}\($0.teamID)" }
        // A Keychain wait leaves `running` nil with a retry pending: turning connections off or
        // signing out meanwhile must still stop it and show that state, not the wait.
        let waitingOnIdentity = identityRetry != nil
        guard key != running || (key == nil && waitingOnIdentity) else { return }
        identityRetry?.cancel()
        identityRetry = nil
        let farewell = IPhoneHostOffline.farewell(running: running, allowed: allowed, account: account) // said before hostd stops or is replaced
        running = key
        hostIdle = false
        updateKeepAwake()
        // A reconcile that changes nothing (same key) leaves the generation alone, so an in-flight
        // start for that key still releases the hold when its endpoint turns out blocked.
        reconcileGeneration += 1
        let generation = reconcileGeneration
        let previous = applying
        let dependencies = dependencies
        let supervisor = supervisor
        let allowed = allowed
        // task-owner: stored in `applying`; each reconcile awaits the one before it
        applying = Task { [weak self, logger, loginKeychain] in
            await previous?.value
            if let farewell { await supervisor.goingOffline(farewell) }
            guard let want, let dependencies else {
                await supervisor.stop(phase: .off)
                if allowed, self?.account == nil { await supervisor.show(.unavailable(IPhoneHostStrings.signedOut)) }
                return
            }
            guard let executable = dependencies.executable else {
                await supervisor.stop(phase: .unavailable(IPhoneHostStrings.unavailable))
                return
            }
            // Removed by the owner (this launch or an earlier one): stay stopped.
            if let key, MobileHostRemovalMarker(directory: dependencies.stateDirectory).account() == key {
                self?.removed = true
                self?.setKeepAwake(false)
                await supervisor.stop(phase: .removed)
                return
            }
            var socket: String
            // A cold launch (T16): the daemon still starts or restores. hostd starts now on the socket the last
            // launch used, and phones wait in it for the daemon (``IPhoneHostDaemonColdStart``), rather than
            // this Mac staying offline to them until the daemon answers.
            let early = dependencies.daemonColdStart().socket
            do {
                if let early { socket = early } else { socket = try await dependencies.daemonSocket() }
                self?.daemonBackoff.reset()
            } catch let blocked as DaemonSocketBlocked {
                // The organization turned cmux-tui's endpoint off: that does not pass by itself, so no
                // retry (review of #36099). `running` keeps the key: a toggle off or a sign-out then
                // differs from it and stops the host as usual, and an account change or toggle back on
                // starts again. Clearing it would let reconcile see nil == nil and skip that stop.
                guard !Task.isCancelled, self?.running == key else { return }
                logger.error("iPhone host not started: \(blocked.reason, privacy: .public)")
                await supervisor.stop(phase: .unavailable(blocked.reason))
                // Nothing to serve: the Mac may sleep (a later reconcile sets it again). Only while no
                // newer reconcile ran: one that started meanwhile set the hold for its own start.
                guard !Task.isCancelled, self?.running == key, self?.reconcileGeneration == generation else { return }
                self?.idleHost()
                return
            } catch {
                // cmux-tui is not connected yet (launch, a daemon restart or update). hostd needs its
                // socket, so try again on the backoff: giving up here left the Mac unregistered until a
                // relaunch or a toggle, and every phone showed it asleep while it was awake (2026-11-05).
                guard !Task.isCancelled, self?.running == key else { return }
                logger.error("iPhone host waits for cmux-tui: \(String(describing: error), privacy: .public)")
                await supervisor.stop(phase: .waiting(String(describing: error)))
                guard !Task.isCancelled, self?.running == key else { return }
                self?.running = nil
                self?.retryStart(for: key)
                return
            }
            do {
                // A dev build with no usable tag would run hostd in nightly's space: it starts none.
                try dependencies.buildSpace.check()
                // This account's own id: another account signed in to this build has its own.
                let identityFile = MobileHostDeviceIdentity(directory: dependencies.stateDirectory, owner: want.userID)
                // task-owner: one file read (or first write) off the main actor; awaited here
                let deviceID = try await Task.detached(priority: .medium) { try identityFile.deviceID() }.value
                self?.resolvedDevice = (want.userID, deviceID)
                // The key phones pin for this Mac (Keychain; created on first use), read off the
                // main actor: a Keychain call must never hold launch (a re-signed rig app's access
                // prompt did, and the watchdog killed it).
                // Named for this build (keychainName), never for the folder above the state folder: with a
                // backend namespace that folder is the namespace, one login item every dev build on that
                // backend shared, readable only by the build that made it (-25293 for the others).
                let store = MobileHostMacIdentityStore(bundleID: dependencies.keychainName
                                                       ?? dependencies.stateDirectory.deletingLastPathComponent().lastPathComponent,
                                                stateDirectory: dependencies.stateDirectory,
                                                keepsKeychainCopy: Self.mayUseFileStoreOnRefusal, loginKeychain: loginKeychain)
                // task-owner: one Keychain read per hostd start; awaited here
                if self?.identityRefusalsKey != key { self?.identityRefusals = 0; self?.identityBackoff.reset() }
                let fileStore = Self.mayUseFileStoreOnRefusal && (self?.identityRefusals ?? 0) >= Self.identityRefusalsBeforeFileKey
                let read = dependencies.macIdentity
                let identity = try await Task.detached { try read?(fileStore) ?? store.loadOrCreate(fileStoreOnRefusal: fileStore) }.value
                self?.identityRefusals = 0
                self?.identityBackoff.reset()
                let name = await dependencies.computerName()
                let chief = await dependencies.chief?()
                // What the daemon is now, before hostd's first line: a phone's first channel already waits for it.
                // Connected meanwhile: hostd starts on the socket the daemon answered on.
                let cold = dependencies.daemonColdStart()
                if early != nil, cold.socket == nil, let connected = try? await dependencies.daemonSocket() { socket = connected }
                guard !Task.isCancelled, self?.running == key else { return }
                self?.hostSocket = cold.socket
                await self?.sendDaemonReadiness()
                let launch = MobileHostLaunch.iPhoneHost(dependencies, executable: executable, account: want, deviceID: deviceID,
                                                         deviceName: name, daemonSocket: socket, chief: chief)
                await supervisor.start(.init(
                    launch: launch, accessToken: dependencies.accessToken, acpmux: dependencies.acpmux,
                    log: dependencies.stateDirectory.appendingPathComponent("cmux-mobile-host.log", isDirectory: false),
                    browserHosts: dependencies.browserHosts, macIdentity: identity,
                    surfaceHosts: dependencies.surfaceHosts, cloudLinks: dependencies.cloudLinks, siteData: dependencies.siteData))
            } catch let refusal as CMUXBuildSpaceError {
                // Does not pass by itself (a rebuild with a tag does): no retry, as for a blocked daemon socket.
                guard !Task.isCancelled, self?.running == key else { return }
                let reason = refusal.localizedDescription
                logger.fault("iPhone host not started: \(reason, privacy: .public)")
                await supervisor.stop(phase: .unavailable(reason))
                guard !Task.isCancelled, self?.running == key, self?.reconcileGeneration == generation else { return }
                self?.idleHost()
            } catch MobileHostMacIdentityError.keychainRefused(let status) {
                // The Keychain holds this Mac's identity but refused the read (locked at login or wake):
                // try again shortly rather than prove a second key the phones would refuse. A stop() or a
                // newer reconcile meanwhile owns what happens next: no retry from this one.
                guard !Task.isCancelled, self?.running == key else { return }
                logger.error("iPhone host waits for the Keychain (\(status, privacy: .public)) to read this Mac's identity")
                await supervisor.stop(phase: .waiting(IPhoneHostStrings.keychainLocked))
                // A newer reconcile (same key after off and on, or A to B to A) owns the state now:
                // this stale start neither ends its hold nor clears its key for a retry of its own.
                guard !Task.isCancelled, self?.running == key, self?.reconcileGeneration == generation else { return }
                // Nothing to serve while it waits: the Mac may sleep (the retry's reconcile sets it again).
                self?.idleHost()
                self?.running = nil
                self?.retryIdentity(for: key)
            } catch {
                logger.error("iPhone host not started: \(String(describing: error), privacy: .public)")
                await supervisor.stop(phase: .waiting(String(describing: error)))
                // A later account or toggle change tries again.
                if self?.running == key { self?.running = nil }
            }
        }
    }
}
