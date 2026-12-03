import CmuxDomain
import CmuxMobileAuth
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation
import UIKit

/// The app's live ports. The composition root builds one at launch.
///
/// It owns the old sign-in model (`CmuxMobileAuthModel`), the old app's store (`AppStore`) and,
/// while an account is signed in, one live coordinator (`LiveCoordinator`: device registration,
/// Mac discovery, a link per Mac, workspace sync, Chiefs). It does for the new app what the old
/// shell's `RootView.accountChanged()` and `signedOut()` did: start live data when an account
/// signs in, stop it and clear the account's data when it signs out.
@MainActor
@Observable
public final class LiveEnvironment {
    public let session: any SessionService
    /// The signed-in account's ports. Non-nil while signed in; a new one for every account.
    public private(set) var account: LiveAccount?
    public let build: BuildInfo

    @ObservationIgnored private let auth: CmuxMobileAuthModel
    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let environment: [String: String]
    @ObservationIgnored private let bundle: Bundle
    @ObservationIgnored private var coordinator: LiveCoordinator?
    @ObservationIgnored private var accountWatch: Watch<AccountKey>?
    @ObservationIgnored private var teamsWatch: Watch<TeamsKey>?
    @ObservationIgnored private var teamLoad: Task<Void, Never>?
    @ObservationIgnored private var appStateObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var launchSettled = false

    /// Who is signed in, once the saved session is read.
    private struct AccountKey: Equatable, Sendable {
        var isResolved: Bool
        var userID: String?
        var isReviewDemo: Bool
    }

    private struct TeamsKey: Equatable, Sendable {
        var userID: String?
        var list: TeamListState
    }

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, bundle: Bundle = .main) {
        self.environment = environment
        self.bundle = bundle
        // A Debug build has a cloud data space of its own, named by its dev tag (Info.plist
        // CmuxMobileDevTag); without a usable tag the old model refuses every cloud call.
        #if DEBUG
        let devBuild = true
        #else
        let devBuild = false
        #endif
        let auth = CmuxMobileAuthModel.live(
            environment: environment,
            bundleIdentifier: bundle.bundleIdentifier,
            devTag: bundle.object(forInfoDictionaryKey: "CmuxMobileDevTag") as? String,
            devBuild: devBuild
        )
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [])
        let session = LiveSession(auth: auth, store: store)
        self.auth = auth
        self.store = store
        self.session = session
        build = BuildInfo(bundle: bundle)

        session.onSelectTeam = { [weak self] id in self?.selectTeam(id) }
        accountWatch = Watch({ [auth] in
            let signedIn = auth.isResolved && auth.isSignedIn
            return AccountKey(isResolved: auth.isResolved, userID: signedIn ? auth.user?.id : nil,
                              isReviewDemo: signedIn && auth.isReviewDemo)
        }, { [weak self] key in self?.accountChanged(key) })
        teamsWatch = Watch({ [auth] in
            TeamsKey(userID: auth.isResolved && auth.isSignedIn ? auth.user?.id : nil, list: auth.teamList)
        }, { [weak self] _ in self?.syncTeams() })
        followApplication()
    }

    // MARK: The account

    private func accountChanged(_ key: AccountKey) {
        guard key.isResolved else { return }
        let firstAnswer = !launchSettled
        launchSettled = true
        guard let userID = key.userID, let user = auth.user, user.id == userID else {
            if account != nil {
                signedOut()
            } else if firstAnswer, !auth.isMock {
                // A launch that finds nobody signed in: an older build's leftovers go.
                AccountSignOut().settleLaunchSignedOut()
            }
            return
        }
        // Sign-in can go straight from one account to another, and the review account's flag can
        // arrive after its cached identity: both start over.
        if let account, account.account.id != userID || account.isReviewDemo != key.isReviewDemo { signedOut() }
        guard account == nil else { return }
        signedIn(user, isReviewDemo: key.isReviewDemo)
    }

    private func signedIn(_ user: CmuxMobileAuthModel.User, isReviewDemo: Bool) {
        // The account's own preferences (its Mac per team, its last team) come back first.
        if !auth.isMock { AccountPreferences.standard.activate(userID: user.id) }
        // The Cloud derives the account's ids from the sign-in project.
        ChiefSources.shared.stackProjectID = auth.stackProjectID
        let userID = user.id
        var coordinator: LiveCoordinator?
        if isReviewDemo {
            // The App Review demo account: its demo Mac and workspaces, and nothing dials a Mac.
            store.loadReviewDemo()
            // Its Cloud Chief, as the coordinator starts it for every other account.
            ChiefSources.shared.start(userID: userID, config: .current(buildSpace: auth.buildSpace)) { [auth] force in
                try await auth.serviceAccessToken(forceRefresh: force, forAccount: userID)
            }
        } else if !auth.isMock, let base = auth.apiBaseURL {
            coordinator = startCoordinator(userID: userID, base: base)
        }
        self.coordinator = coordinator
        account = LiveAccount(
            account: Account(id: user.id, displayName: user.name, email: user.email),
            store: store, coordinator: coordinator, isReviewDemo: isReviewDemo
        )
        syncTeams()
        teamLoad?.cancel()
        teamLoad = Task { [auth] in await auth.loadTeams() }
    }

    /// The live coordinator of a signed-in account, built and started as the old shell did
    /// (`LiveCoordinator.forAccount` and `RootView.accountChanged()`).
    private func startCoordinator(userID: String, base: URL) -> LiveCoordinator {
        let api = LiveAPI(baseURL: base, buildSpace: auth.buildSpace) { [auth] in
            try await auth.serviceAccessToken(forceRefresh: $0, forAccount: userID)
        }
        let coordinator = LiveCoordinator(
            store: store,
            api: api,
            identity: DeviceIdentity.load(userID: userID),
            userID: userID,
            deviceName: DeviceInstanceName(device: UIDevice.current.name, bundle: bundle).value,
            transport: Self.linkTransport(SettingsStore().transport),
            relayOnly: DeveloperOptions.relayOnly,
            blockUDP: DeveloperOptions.blockUDP,
            dialer: FFIMacLinkDialer(buildSpace: Result { try auth.buildSpace.headerValue() }),
            keys: PhoneKeys(userID: userID)
        )
        coordinator.onFollow = { [auth] teamID in
            // The phone moved to the team where the account's Mac is: the account remembers it.
            guard !teamID.hasPrefix("personal-") else { return }
            Task { await auth.selectTeam(teamID) }
        }
        // The incident watch follows the app in front from UIKit, starting with its state now.
        coordinator.followApplicationState()
        // The new app lists every Mac's workspaces from its first screen, so every listed Mac
        // dials (the old app dialed only the focused Mac until its Workspaces list showed).
        coordinator.showing(macIDs: nil)
        // Before the session ends, while the token still works: open connectivity incidents end,
        // and the service stops pushing to this phone. The Macs keep their approval of it.
        auth.willSignOut = AccountSignOut().willSignOut { [weak coordinator] in
            await coordinator?.endIncidentsBeforeSignOut()
            await coordinator?.push.unregister()
        }
        #if DEBUG
        // Test-only (compiled out of Release): the hand-off names the tagged Mac to focus; a
        // device id, no secret. Pairing is still the Mac's decision.
        if let mac = environment["CMUX_MOBILE_FOCUS_MAC"], !mac.isEmpty { coordinator.dogfoodFocusMacID = mac }
        #endif
        return coordinator
    }

    /// Every sign-out path lands here (the app's Sign Out, a session the service ended, another
    /// account signing in): live data stops, and the account's teams, Macs, workspaces and kept
    /// lists leave memory and disk. The phone keeps its identity for the account (device ids,
    /// keys, pinned Macs), so its Macs' approvals hold when the same account signs in again.
    private func signedOut() {
        guard let ending = account else { return }
        account = nil
        ending.stop()
        teamLoad?.cancel()
        teamLoad = nil
        auth.willSignOut = nil
        let live = coordinator
        coordinator = nil
        if ending.isReviewDemo { ChiefSources.shared.stop() }
        if !auth.isMock {
            // Stops the coordinator, clears the Feed, the snapshots and the kept chats, and puts
            // the account's preferences away under its id.
            AccountSignOut().signedOut(userID: ending.account.id, session: live)
        }
        store.resetForSignOut()
    }

    // MARK: Teams

    /// The account's teams into the store and the coordinator, as the old shell's `syncTeams()`:
    /// the list this phone last saw shows at once; the fresh one starts the active team.
    private func syncTeams() {
        guard let account, !account.isReviewDemo, let teams = auth.teamsForDisplay() else { return }
        if let coordinator, auth.teamList.isLoaded {
            coordinator.applyAccountTeams(teams, selectedID: auth.selectedTeamID)
        } else if auth.apiBaseURL != nil {
            // Before the fresh list: a kept one (or the personal space) shows without restarting.
            LiveCoordinator.showAccountTeams(teams, selectedID: auth.selectedTeamID, userID: account.account.id, in: store)
            coordinator?.restoreFeedForActiveTeam()
        } else if !teams.isEmpty {
            store.applyLiveTeams(teams, selectedID: auth.selectedTeamID)
        }
    }

    /// The person picked a team: its Macs, workspaces and Chiefs replace the last team's.
    private func selectTeam(_ id: String) {
        store.selectTeam(id)
        coordinator?.activeTeamChanged(byUser: true)
    }

    // MARK: The app in front and in the background

    /// The links follow the app's state as the old shell's scene-phase handler made them: back
    /// in front they are checked or redialed, in the background they are kept only as long as
    /// iOS allows.
    private func followApplication() {
        let center = NotificationCenter.default
        appStateObservers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.coordinator?.foreground() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.coordinator?.background() }
            },
        ]
    }

    /// The link layer's transport for the Settings choice.
    private static func linkTransport(_ setting: CmuxMobileModel.TransportKind) -> CmuxMobileTransport.TransportKind {
        switch setting {
        case .webrtc: .webRTC
        case .wireguard: .wireGuard
        case .tailscale: .tailnet
        }
    }
}

/// One signed-in account's ports, all reading the same live coordinator.
@MainActor
public final class LiveAccount {
    public let account: Account
    public let macs: any MacDirectory
    public let workspaces: any WorkspaceRepository
    public let chiefs: any ChiefRepository
    public let conversations: any ChiefConversations

    /// The App Review demo account: made-up Macs and workspaces from the old store, no links.
    let isReviewDemo: Bool
    /// What a tab's content needs of the old layer (`TabContentAccess.swift`).
    package let tabContent: TabContentAccess
    private let liveMacs: LiveMacDirectory
    private let liveWorkspaces: LiveWorkspaces
    private let liveChiefs: LiveChiefs
    private let liveConversations = LiveConversations()

    init(account: Account, store: AppStore, coordinator: LiveCoordinator?, isReviewDemo: Bool) {
        self.account = account
        self.isReviewDemo = isReviewDemo
        tabContent = TabContentAccess(store: store, coordinator: coordinator, accountID: account.id, isReviewDemo: isReviewDemo)
        liveMacs = LiveMacDirectory(store: store, coordinator: coordinator)
        liveWorkspaces = LiveWorkspaces(store: store, coordinator: coordinator)
        liveChiefs = LiveChiefs(store: store, coordinator: coordinator, accountID: account.id)
        macs = liveMacs
        workspaces = liveWorkspaces
        chiefs = liveChiefs
        conversations = liveConversations
    }

    /// The account signed out: the adapters stop following the old state and end their streams.
    func stop() {
        liveMacs.stop()
        liveWorkspaces.stop()
        liveChiefs.stop()
        liveConversations.stop()
    }
}

/// The app's environment over the live ports: what the composition root hands the shell.
@MainActor
@Observable
public final class LiveAppEnvironment: AppEnvironment {
    public let session: any SessionService
    public let build: BuildInfo
    public let isSampleData = false
    @ObservationIgnored private let live: LiveEnvironment

    public init(build: BuildInfo) {
        let live = LiveEnvironment()
        self.live = live
        self.build = build
        session = live.session
    }

    /// The signed-in account's ports; a new scope for every account.
    public var scope: AccountScope? {
        live.account.map {
            AccountScope(account: $0.account, macs: $0.macs, chiefs: $0.chiefs, workspaces: $0.workspaces,
                         conversations: $0.conversations)
        }
    }

    /// The signed-in account's door to the old layer for tab content (`TabContentAccess.swift`).
    package var tabContent: TabContentAccess? { live.account?.tabContent }
}

extension BuildInfo {
    /// What the bundle's Info.plist says this build is.
    init(bundle: Bundle) {
        func text(_ key: String) -> String? {
            let value = (bundle.object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespaces)
            return value?.isEmpty == false ? value : nil
        }
        var tag = text("CmuxMobileTag")
        if tag?.hasPrefix(".") == true { tag?.removeFirst() }
        self.init(
            version: text("CFBundleShortVersionString") ?? "",
            build: text("CFBundleVersion") ?? "",
            tag: tag?.isEmpty == false ? tag : nil,
            commit: text("CmuxMobileSourceCommit")
        )
    }
}
