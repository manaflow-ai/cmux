public import AppKit
import CmuxEgress
public import CmuxNextActions
public import CmuxNextCloud
import CmuxNextCompat
package import CmuxNextPages
public import CmuxNextSettings
public import Foundation
import Observation

package nonisolated extension InternalPageID {
    /// Isolated Teams & Collaboration top page (`labs.teamsCollab`, off by default).
    static let teamsCollab = InternalPageID(rawValue: "teams-collab")
}

/// Host callbacks connecting `CmuxNextCollab` to the concrete macOS app without coupling `CmuxNextCollab` to `CmuxNextApp`.
@MainActor
public struct CollabHostCallbacks {
    public var settings: @MainActor () -> SettingsController?
    public var cloudAuth: @MainActor () -> CloudAuth
    public var cloudAPIBaseURL: @MainActor () -> URL?
    public var workspaceCandidates: @MainActor () -> [CollabWorkspaceCandidate]
    public var showPersonalWorkspace: @MainActor (String?) -> Void
    public var revealRemoteWorkspace: @MainActor (String) -> Bool
    public var showCollabPage: @MainActor () -> Void
    public var leaveTopPage: @MainActor () -> Void

    public init(
        settings: @escaping @MainActor () -> SettingsController?,
        cloudAuth: @escaping @MainActor () -> CloudAuth,
        cloudAPIBaseURL: @escaping @MainActor () -> URL?,
        workspaceCandidates: @escaping @MainActor () -> [CollabWorkspaceCandidate],
        showPersonalWorkspace: @escaping @MainActor (String?) -> Void,
        revealRemoteWorkspace: @escaping @MainActor (String) -> Bool,
        showCollabPage: @escaping @MainActor () -> Void,
        leaveTopPage: @escaping @MainActor () -> Void
    ) {
        self.settings = settings
        self.cloudAuth = cloudAuth
        self.cloudAPIBaseURL = cloudAPIBaseURL
        self.workspaceCandidates = workspaceCandidates
        self.showPersonalWorkspace = showPersonalWorkspace
        self.revealRemoteWorkspace = revealRemoteWorkspace
        self.showCollabPage = showCollabPage
        self.leaveTopPage = leaveTopPage
    }
}

/// Self-contained host service for the isolated Teams & Collaboration module (`labs.teamsCollab`, off by default).
///
/// While `labs.teamsCollab` is false:
/// - Makes zero HTTP requests and opens zero WebSocket connections.
/// - Leaves all local/offline and non-collaboration remote workspace flows untouched.
/// - Refuses `collab.*` palette actions cleanly.
@MainActor
public final class CollabHost: CollabAppBridge {
    /// Observable collaboration store driving `CollabSurfaceView`.
    public let store: CollabStore
    private let callbacks: CollabHostCallbacks
    private var views: [String: CollabSurfaceView] = [:]
    private var settingsObservation: OwnedTask?
    private var authObservation: OwnedTask?
    private var explicitBaseURLOverride: URL?
    private var explicitAuthOverride: CollabAuthContext?
    private var debugEnabledOverride: Bool?

    /// Creates a collaboration host, registers its gated palette actions, and starts settings/auth observation if available.
    public init(registry: ActionRegistry, callbacks: CollabHostCallbacks) {
        self.callbacks = callbacks
        let box = WeakCollabHostBox()
        let client = CollabHTTPClient(
            baseURL: { await box.resolvedBaseURL() },
            auth: { await box.resolvedAuth() },
            isEnabled: { await box.isEnabled() }
        )
        let connector = URLSessionCollabSocketConnector(client: client)
        let socket = CollabRoomSocket(connector: connector)
        store = CollabStore(client: client, socket: socket, isEnabled: false)
        box.value = self
        store.bridge = self
        registerActions(on: registry)
        if let settings = callbacks.settings() {
            start(settings: settings)
        }
    }

    /// True only when explicitly opted in via `labs.teamsCollab`, `CMUX_TEAMS_COLLAB=1`, or a DEBUG override.
    public var isEnabled: Bool {
        if let debugEnabledOverride { return debugEnabledOverride }
        if ProcessInfo.processInfo.environment["CMUX_TEAMS_COLLAB"] == "1" { return true }
        guard let root = callbacks.settings()?.snapshot.root else { return false }
        return root.value(at: CmuxConfigSnapshot.teamsCollabPath)?.boolValue ?? CmuxConfigSnapshot.teamsCollabDefault
    }

    /// Starts observing `labs.teamsCollab`, `labs.teamsCollabURL`, and `CloudAuth`.
    /// Performs zero network traffic while `labs.teamsCollab` is false.
    public func start(settings: SettingsController) {
        settingsObservation = Task { [weak self, weak settings] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            for await values in ObservationStream({ [weak self] () -> (Bool, String) in
                let enabled = self?.isEnabled ?? false
                let url = settings.snapshot.root.value(at: CmuxConfigSnapshot.teamsCollabURLPath)?.stringValue ?? ""
                return (enabled, url)
            }) {
                guard let self else { return }
                let trimmed = values.1.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let url = URL(string: trimmed) {
                    CmuxEgress.allowNamed(url)
                }
                let wasEnabled = store.state.isEnabled
                store.setEnabled(values.0)
                if values.0 && !wasEnabled {
                    await store.refresh()
                }
            }
        }.owned()

        authObservation = Task { [weak self] in
            guard let self else { return }
            let auth = callbacks.cloudAuth()
            for await _ in ObservationStream({ (auth.isSignedIn, auth.user?.id, auth.activeTeam.id, auth.activeTeam.teams.count) }) {
                guard store.state.isEnabled else { continue }
                store.syncFromBridge()
                if auth.isSignedIn {
                    await store.refresh()
                }
            }
        }.owned()
    }

    /// Builds and tracks a native `CollabSurfaceView` for a top-page tab key.
    public func makeView(for key: String) -> NSView {
        let view = CollabSurfaceView(store: store)
        views[key] = view
        return view
    }

    /// Opens the Teams & Collaboration top page in the active window.
    public func showPage() {
        callbacks.showCollabPage()
    }

    /// Leaves the active window's top page cleanly.
    public func leavePage() {
        callbacks.leaveTopPage()
    }

    /// Re-renders all mounted surfaces synchronously (used by deterministic captures).
    public func renderNow() {
        for view in views.values { view.renderNow() }
    }

    /// Shows or hides the explicit share remote workspace sheet on mounted surfaces.
    public func setShareSheetVisible(_ visible: Bool) {
        for view in views.values { view.setShareSheetVisible(visible) }
    }

    /// Overrides enabled state and/or test endpoint (DEBUG verification only).
    public func setDebugOverride(enabled: Bool?, baseURL: URL? = nil, auth: CollabAuthContext? = nil) {
        debugEnabledOverride = enabled
        explicitBaseURLOverride = baseURL
        explicitAuthOverride = auth
        if let baseURL { CmuxEgress.allowNamed(baseURL) }
        store.setEnabled(isEnabled)
    }

    fileprivate func resolvedBaseURL() -> URL? {
        if let explicitBaseURLOverride { return explicitBaseURLOverride }
        if let env = ProcessInfo.processInfo.environment["CMUX_COLLAB_API_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty, let url = URL(string: env) {
            return url
        }
        if let configured = callbacks.settings()?.snapshot.root.value(at: CmuxConfigSnapshot.teamsCollabURLPath)?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty, let url = URL(string: configured) {
            CmuxEgress.allowNamed(url)
            return url
        }
        return callbacks.cloudAPIBaseURL()
    }

    fileprivate func resolvedAuth() async -> CollabAuthContext? {
        if let explicitAuthOverride { return explicitAuthOverride }
        let auth = callbacks.cloudAuth()
        guard let token = await auth.restoredAccessToken(), !token.isEmpty else { return nil }
        return CollabAuthContext(bearerToken: token, teamID: auth.activeTeam.id)
    }

    // MARK: - CollabAppBridge

    public func currentUser() -> (id: String, displayName: String)? {
        let auth = callbacks.cloudAuth()
        guard auth.isSignedIn, let user = auth.user else { return nil }
        let name = user.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = (name?.isEmpty == false ? name! : user.primaryEmail) ?? user.id
        return (user.id, display)
    }

    public func availableTeams() -> [CollabTeam] {
        callbacks.cloudAuth().activeTeam.teams.map { team in
            CollabTeam(id: team.id, name: team.displayName, isPersonal: false, unreadCount: 0)
        }
    }

    public func activeTeamID() -> String? {
        callbacks.cloudAuth().activeTeam.id
    }

    public func selectTeam(id: String) async throws {
        try await callbacks.cloudAuth().activeTeam.select(id)
    }

    public func workspaceCandidates() -> [CollabWorkspaceCandidate] {
        callbacks.workspaceCandidates()
    }

    public func showPersonalWorkspace(id: String?) {
        callbacks.showPersonalWorkspace(id)
    }

    public func revealRemoteWorkspace(remoteWorkspaceID: String) -> Bool {
        callbacks.revealRemoteWorkspace(remoteWorkspaceID)
    }

    // MARK: - Palette actions

    private func registerActions(on registry: ActionRegistry) {
        let disabledNotice: @MainActor @Sendable () -> String? = { [weak self] in
            self?.isEnabled == true
                ? nil
                : "Teams Collaboration is off. Turn on Settings > Advanced > Labs > Teams Collaboration."
        }
        registry.register(Action(
            id: "collab.show",
            title: "Open Teams & Channels",
            keywords: ["teams", "channels", "collab", "multiplayer", "slack", "presence"],
            unavailableReason: disabledNotice,
            handler: { [weak self] in self?.showPage() }
        ))
        registry.register(Action(
            id: "collab.shareRemoteWorkspace",
            title: "Share Remote Workspace…",
            keywords: ["teams", "share", "collab", "remote", "workspace", "multiplayer"],
            unavailableReason: disabledNotice,
            handler: { [weak self] in
                self?.showPage()
                self?.setShareSheetVisible(true)
            }
        ))
    }
}

@MainActor
private final class WeakCollabHostBox {
    weak var value: CollabHost?
    func isEnabled() -> Bool { value?.isEnabled ?? false }
    func resolvedBaseURL() -> URL? { value?.resolvedBaseURL() }
    func resolvedAuth() async -> CollabAuthContext? { await value?.resolvedAuth() }
}
