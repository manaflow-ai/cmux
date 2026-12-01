import CMUXAuthCore
import CmuxFeedPushCore
import CmuxHomeCore
import CmuxHomeUI
import CmuxiOSAuth
import CmuxiOSIdentity
import CmuxiOSPush
import CmuxMobileSupport
#if canImport(CmuxMobileFFI)
import CmuxMobileFFI
#endif
import Foundation
import OSLog
import UIKit
import UserNotifications

/// The composition root: built once at launch, owns every long-lived object.
/// No singletons below it; everything is injected.
@MainActor
final class AppContainer {
    let auth: StackAuthGate
    let devOptions: DevOptions
    let push: PushRegistration
    /// The install principal (nil when no API origin is configured).
    let identity: InstallIdentity?
    /// Account changes apply in order (sign-in, sign-out, switch).
    private var accountChanges: Task<Void, Never>?
    let feedResponder: FeedNotificationResponder
    /// Feed answers and other owner ops as this install.
    let ops: any CloudOpsSending
    /// Signs an approve answer with this phone's presence key (cx-aocz); nil
    /// without an API origin.
    let approveSigner: (any FeedApproveSigning)?
    private let notificationDelegate: NotificationDelegate
    private(set) var home: HomeStore?
    /// The Hosted Chief check for `home`: its card while the Chief does not
    /// answer, and Turn On (nil for a source without Cloud Chief brains).
    private(set) var chiefBrain: HomeChiefBrainModel?
    /// Which chat server Home uses (Settings > Chat Server), persisted.
    let chatServers = HomeChatServerStore(defaults: .standard)
    /// The wire source behind `home`, shut down when Home is rebuilt.
    private var homeSource: WireHomeSource?
    /// DEBUG previews, the gallery and UI tests keep the mock owner.
    private let homeUsesMock: Bool
    /// Action Button / Siri / Shortcuts Chief calls (ios-action-button-DESIGN.md).
    private(set) lazy var chiefCall = ChiefCallLauncher(store: { [weak self] in self?.home },
                                                         notesRoot: ChiefCallLauncher.defaultNotesRoot())
    /// The account and server `home` was built for.
    private var homeKey: String?
    /// Set while the API Worker refuses this app version (enterprise P17,
    /// `client.too_old`); Home shows it as an update-required banner.
    private(set) var updateRequired: HomeUpdateRequired? {
        didSet { if updateRequired != oldValue { onUpdateRequiredChange?(updateRequired) } }
    }
    var onUpdateRequiredChange: ((HomeUpdateRequired?) -> Void)?
    /// Dials Home's sockets again when the app comes to the foreground.
    private var foregroundObserver: (any NSObjectProtocol)?
    /// This build's cloud data space: every request to the cmux cloud
    /// (`CMUXCloudAPIBaseURL`) from a tagged DEBUG build carries `X-Cmux-Build-Space: dev:<tag>`;
    /// release and TestFlight send no header; a DEBUG build without a usable `CMUXDevTag` is
    /// misconfigured and its cloud clients refuse every call (``CMUXBuildSpaceError``).
    let buildSpace: CMUXBuildSpaceState

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let composition = MobileAuthComposition(
            environment: environment,
            reachability: PathReachability()
        )
        auth = StackAuthGate(composition: composition)
        devOptions = DevOptions(environment: environment)
        #if DEBUG
        homeUsesMock = ["CMUX_IOS_HOME_PREVIEW", "CMUX_IOS_GALLERY", "CMUX_IOS_HOME_MOCK"].contains { environment[$0] == "1" }
        #else
        homeUsesMock = false
        #endif
        #if DEBUG
        let devBuild = true
        #else
        let devBuild = false
        #endif
        let buildSpace = Self.buildSpace(infoDictionary: Bundle.main.infoDictionary, devBuild: devBuild)
        self.buildSpace = buildSpace
        if let refusal = buildSpace.refusal {
            Logger(subsystem: "dev.cmux.ios", category: "identity").fault("cloud calls refused: \(refusal.localizedDescription, privacy: .public)")
        }
        // Feed pushes (plans/cmux-next/feed.md 7.3) go through the API Worker as
        // this install's principal (identity D5, InstallIdentity).
        let base = Self.cloudAPIBaseURL()
        let madeIdentity = base.map {
            InstallIdentity(baseURL: $0, bundleID: Bundle.main.bundleIdentifier ?? "", deviceName: UIDevice.current.name,
                            buildSpace: buildSpace)
        }
        identity = madeIdentity
        let ops: any CloudOpsSending
        let reader: CloudReadClient?
        if let base, let madeIdentity {
            ops = CloudOpsClient(baseURL: base, tokens: IdentityTokens(identity: madeIdentity), buildSpace: buildSpace)
            reader = CloudReadClient(baseURL: base, tokens: IdentityTokens(identity: madeIdentity), buildSpace: buildSpace)
        } else {
            ops = DisabledCloudOps()
            reader = nil
        }
        self.ops = ops
        if let madeIdentity, let reader {
            approveSigner = FeedApproveSigner(installIdentity: madeIdentity, reader: reader,
                                              bundleID: Bundle.main.bundleIdentifier ?? "")
        } else {
            approveSigner = nil
        }
        #if DEBUG
        let environment: CloudOp.APNsEnvironment = .development
        #else
        let environment: CloudOp.APNsEnvironment = .production
        #endif
        push = PushRegistration(ops: ops, topic: Bundle.main.bundleIdentifier ?? "", environment: environment)
        feedResponder = FeedNotificationResponder(ops: ops, reader: reader)
        notificationDelegate = NotificationDelegate(responder: feedResponder)
        UNUserNotificationCenter.current().delegate = notificationDelegate
        // A banner answer can arrive before auth restores (background launch):
        // bind the last user now; minting needs only its record and the key.
        if let madeIdentity { accountChanges = Task { await madeIdentity.restoreLast() } }
        // P17: a too-old refusal from the API Worker becomes Home's banner.
        if let madeIdentity {
            let report: @Sendable (ClientUpdateRequired?) async -> Void = { [weak self] required in
                await self?.setUpdateRequired(required.map { HomeUpdateRequired(minimumVersion: $0.minimumVersion) })
            }
            Task { await madeIdentity.observeUpdateRequired(report) }
        }
        // L14-2: a user sign-out removes the push target and revokes the
        // install while the Stack session still works. A passive sign-out
        // (expired session) cannot revoke; it still removes the push target.
        let pushRef = push
        auth.beforeSignOut = {
            guard let identity = madeIdentity, let user = await identity.current else { return }
            await pushRef.signOut(of: user)
            do { try await identity.revoke(user) } catch {
                Logger(subsystem: "dev.cmux.ios", category: "identity").error("install revoke failed")
            }
        }
        // Back in the foreground: a socket waiting out its backoff dials now.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if let chiefBrain = self?.chiefBrain {
                    // task-owner: one brain read; ends with its answer
                    Task { await chiefBrain.refresh() }
                }
                guard let source = self?.homeSource else { return }
                // task-owner: one reconnect nudge; ends at once
                Task { await source.reconnectNow() }
            }
        }
        feedResponder.openItem = { item in
            // The feed list is not on iPhone yet; Home stays in front.
            Logger(subsystem: "dev.cmux.ios", category: "push").info("open feed item \(item, privacy: .public)")
        }
    }

    func setUpdateRequired(_ requirement: HomeUpdateRequired?) {
        updateRequired = requirement
    }

    /// The build's space from its `CMUXDevTag` (empty, or an unexpanded `$(CMUX_DEV_TAG)`, in
    /// release and TestFlight builds), sanitized like `scripts/lib/mobile-attach.sh`. A DEBUG build
    /// (`devBuild`) with no usable tag is misconfigured, never nightly.
    static func buildSpace(infoDictionary: [String: Any]?, devBuild: Bool) -> CMUXBuildSpaceState {
        CMUXBuildSpaceState(devBuild: devBuild, devTag: AppVersionInfo(infoDictionary: infoDictionary, isDevBuild: true).devTag)
    }

    /// `CMUXCloudAPIBaseURL` from Info.plist (set per configuration in the
    /// xcconfigs). Missing or not https: no ops at all (fail closed), never a
    /// fallback origin that could receive a production credential.
    private static func cloudAPIBaseURL() -> URL? {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CMUXCloudAPIBaseURL") as? String ?? ""
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespaces)), url.scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// The Home store for the signed-in account on the chosen chat server:
    /// the cmux cloud (Stack Bearer, `CMUXCloudAPIBaseURL`) or a self-hosted
    /// server on the tailnet (no Authorization; the Tailscale app carries it).
    /// Previews, the gallery and UI tests use the mock owner.
    func homeStore(for account: SignedInAccount) -> HomeStore {
        let server = homeUsesMock ? HomeChatServer.hosted : chatServers.load()
        let key = "\(account.userID)|\(server)"
        if let home, homeKey == key { return home }
        dropHome()
        homeKey = key
        let source = makeHomeSource(server: server, account: account)
        let store = HomeStore(source: source, rules: Self.homeRules, blobCacheDirectory: HomeStore.defaultBlobCacheDirectory)  // the app's own attachment folder, which this store owns
        store.start()
        home = store
        chiefBrain = (source as? any HomeChiefBrainControlling).map { HomeChiefBrainModel(control: $0) }
        return store
    }

    /// Saves a new chat server choice; the next `homeStore(for:)` builds Home on it.
    func setChatServer(_ server: HomeChatServer) {
        chatServers.save(server)
    }

    private func makeHomeSource(server: HomeChatServer, account: SignedInAccount) -> any HomeSource {
        guard !homeUsesMock else { return Self.previewMock() }
        let source: WireHomeSource
        switch server {
        case .hosted:
            // No API origin configured: fail closed with the mock, never a fallback origin.
            guard let base = Self.cloudAPIBaseURL() else { return MockHomeSource(rules: Self.homeRules) }
            let coordinator = auth.coordinator
            let bearer = StackHomeBearer { forceRefresh in
                if forceRefresh { return try await coordinator.forceRefreshAccessToken() }
                return try await coordinator.accessToken()
            }
            source = WireHomeSource(baseURL: base, auth: .stack(bearer), displayName: account.displayName,
                                    buildSpace: buildSpace)
        case .selfHosted(let url):
            // The user's own server, not the cmux cloud: no build space.
            source = WireHomeSource(baseURL: url, auth: .tailscale, displayName: account.displayName)
        }
        homeSource = source
        return source
    }

    /// CmuxHomeCore's chat rules (thought headlines, the Chiefs that answer) over cmux-mobile-ffi's
    /// `homeJson`, the Rust the Mac asks through `cmux_home_call`. Before the first mobile-ffi pin the
    /// app links no CmuxMobileFFI and the rules answer nothing (no thought narration).
    private static var homeRules: HomeChatRules {
        #if canImport(CmuxMobileFFI)
        HomeChatRules { op, json in try homeJson(operation: op, request: json) }
        #else
        .none
        #endif
    }

    /// The DEBUG mock owner; `CMUX_IOS_PREVIEW_CHIEF_OFF=1` gives it a Hosted
    /// Chief whose brain is off, so Home shows the Chief card (simulator screenshots).
    private static func previewMock() -> MockHomeSource {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_IOS_PREVIEW_CHIEF_OFF"] == "1" {
            return MockHomeSource(options: .init(hostedChiefBrain: false), rules: homeRules)
        }
        #endif
        return MockHomeSource(rules: homeRules)
    }

    /// Stops Home and closes its sockets.
    private func dropHome() {
        home?.stop()
        home = nil
        chiefBrain = nil
        homeKey = nil
        if let old = homeSource {
            // task-owner: one shutdown; ends with it
            Task { await old.shutdown() }
        }
        homeSource = nil
    }

    /// Signing out drops the account's Home mirror.
    func signedIn(account: SignedInAccount) {
        let coordinator = auth.coordinator
        let identity = self.identity
        let push = self.push
        let previous = accountChanges
        accountChanges = Task {
            await previous?.value
            if let replaced = await identity?.signedIn(stackUser: account.userID,
                                                      sessionToken: { @MainActor in try await coordinator.accessToken() }) {
                // A direct switch: the old account's target goes first.
                await push.signOut(of: replaced)
                await identity?.signedOut(of: replaced)
            }
            await push.start(for: account.userID)
        }
    }

    func signedOut() {
        let identity = self.identity
        let push = self.push
        let previous = accountChanges
        // Remove the push target as the signed-out user's install, then forget it.
        accountChanges = Task {
            await previous?.value
            guard let user = await identity?.current else { return }
            await push.signOut(of: user)
            await identity?.signedOut(of: user)
        }
        chiefCall.signedOut()
        dropHome()
    }

    var apiBaseURL: String { auth.composition.config.apiBaseURL }
}

/// Adapts the install principal to the push client's token seam.
struct IdentityTokens: InstallTokenProviding {
    let identity: InstallIdentity
    func installToken(for user: String?) async throws -> String { try await identity.token(for: user) }
    func invalidate(for user: String?) async { await identity.invalidate(for: user) }
}
