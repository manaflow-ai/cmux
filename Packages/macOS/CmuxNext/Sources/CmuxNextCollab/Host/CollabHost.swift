public import AppKit
import CmuxEgress
public import CmuxNextActions
public import CmuxNextCloud
import CmuxNextCompat
package import CmuxNextPages
public import CmuxNextPalette
public import CmuxNextSettings
public import CmuxNextSidebar
public import Foundation
import Observation

package nonisolated extension InternalPageID {
    /// Isolated Teams & Collaboration channel/Chief stage page (`labs.teamsCollab`, off by default).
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
    public var setSidebarWidth: @MainActor (CGFloat?) -> CGFloat?

    public init(
        settings: @escaping @MainActor () -> SettingsController?,
        cloudAuth: @escaping @MainActor () -> CloudAuth,
        cloudAPIBaseURL: @escaping @MainActor () -> URL?,
        workspaceCandidates: @escaping @MainActor () -> [CollabWorkspaceCandidate],
        showPersonalWorkspace: @escaping @MainActor (String?) -> Void,
        revealRemoteWorkspace: @escaping @MainActor (String) -> Bool,
        showCollabPage: @escaping @MainActor () -> Void,
        leaveTopPage: @escaping @MainActor () -> Void,
        setSidebarWidth: @escaping @MainActor (CGFloat?) -> CGFloat? = { _ in nil }
    ) {
        self.settings = settings
        self.cloudAuth = cloudAuth
        self.cloudAPIBaseURL = cloudAPIBaseURL
        self.workspaceCandidates = workspaceCandidates
        self.showPersonalWorkspace = showPersonalWorkspace
        self.revealRemoteWorkspace = revealRemoteWorkspace
        self.showCollabPage = showCollabPage
        self.leaveTopPage = leaveTopPage
        self.setSidebarWidth = setSidebarWidth
    }
}

/// Self-contained host service for the isolated Teams & Collaboration module (`labs.teamsCollab`, off by default).
///
/// While `labs.teamsCollab` is false:
/// - Makes zero HTTP requests and opens zero WebSocket connections.
/// - Leaves cmux's primary sidebar, footer, Dock badge, Classic, local/offline, and remote workspace flows untouched.
/// - Refuses `collab.*` palette actions cleanly.
@MainActor
public final class CollabHost: CollabAppBridge {
    /// Observable collaboration store driving the primary sidebar tree and `CollabChannelStageView`.
    public let store: CollabStore
    internal let callbacks: CollabHostCallbacks
    private var views: [String: CollabChannelStageView] = [:]
    private var sidebarBindings: [SidebarBinding] = []
    private var settingsObservation: OwnedTask?
    private var authObservation: OwnedTask?
    private var stateObservation: OwnedTask?
    private var explicitBaseURLOverride: URL?
    private var explicitAuthOverride: CollabAuthContext?
    internal var debugEnabledOverride: Bool?
    internal var debugVariantOverride: CollabSidebarVariant?
    internal var previewVariant: CollabSidebarVariant?
    internal var pendingVariant: (token: Int, variant: CollabSidebarVariant)?
    internal var variantWriteToken = 0

    private struct SidebarBinding {
        weak var header: CollabSidebarTeamHeaderView?
        weak var sidebarView: SidebarView?
        var onRefresh: @MainActor () -> Void
    }

    /// Creates a collaboration host, registers its gated palette actions, and starts settings/auth observation.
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
        observeStoreForSidebars()
        if let settings = callbacks.settings() {
            start(settings: settings)
        }
    }

    /// Persisted integrated sidebar variant (`labs.teamsCollabStyle` + backward-compatible `labs.teamsCollab`, `.off` by default).
    public var persistedVariant: CollabSidebarVariant {
        if let debugVariantOverride { return debugVariantOverride }
        if let debugEnabledOverride { return debugEnabledOverride ? .integrated : .off }
        if let pendingVariant { return pendingVariant.variant }
        if ProcessInfo.processInfo.environment["CMUX_TEAMS_COLLAB"] == "1" { return .integrated }
        guard let root = callbacks.settings()?.snapshot.root else { return .off }
        return CollabSidebarVariant.resolve(
            explicitEnabled: root.value(at: CmuxConfigSnapshot.teamsCollabPath)?.boolValue,
            explicitStyle: root.value(at: CmuxConfigSnapshot.teamsCollabStylePath)?.stringValue
        )
    }

    /// Active visual variant currently rendered (live preview while already enabled, else persisted variant).
    /// Previewing while `persistedVariant == .off` never starts networking or mutates the sidebar.
    public var activeVariant: CollabSidebarVariant {
        if let previewVariant, persistedVariant.isEnabled, previewVariant.isEnabled {
            return previewVariant
        }
        return persistedVariant
    }

    /// True only when explicitly opted in via `labs.teamsCollabStyle` / `labs.teamsCollab`, `CMUX_TEAMS_COLLAB=1`, or a DEBUG override.
    public var isEnabled: Bool { persistedVariant.isEnabled }

    /// Starts observing `labs.teamsCollab`, `labs.teamsCollabStyle`, `labs.teamsCollabURL`, and `CloudAuth`.
    /// Performs zero network traffic while disabled.
    public func start(settings: SettingsController) {
        settingsObservation = Task { [weak self, weak settings] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            var previousRawEnabled: Bool?
            var previousRawStyle: String?
            for await values in ObservationStream({ [weak self] () -> (CollabSidebarVariant, String, Bool?, String?) in
                let variant = self?.activeVariant ?? .off
                let root = settings.snapshot.root
                let url = root.value(at: CmuxConfigSnapshot.teamsCollabURLPath)?.stringValue ?? ""
                let rawEnabled = root.value(at: CmuxConfigSnapshot.teamsCollabPath)?.boolValue
                let rawStyle = root.value(at: CmuxConfigSnapshot.teamsCollabStylePath)?.stringValue
                return (variant, url, rawEnabled, rawStyle)
            }) {
                guard let self else { return }
                let (observedVariant, urlText, rawEnabled, rawStyle) = values
                let toggledOffViaLegacySwitch = (previousRawEnabled == true && rawEnabled == false && rawStyle == previousRawStyle && observedVariant.isEnabled)
                previousRawEnabled = rawEnabled
                previousRawStyle = rawStyle
                if toggledOffViaLegacySwitch {
                    await self.commitVariant(.off)
                    continue
                }
                let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let url = URL(string: trimmed) {
                    CmuxEgress.allowNamed(url)
                }
                let wasEnabled = store.state.isEnabled
                store.setSidebarVariant(observedVariant)
                if !observedVariant.isEnabled && wasEnabled {
                    callbacks.leaveTopPage()
                }
                notifySidebarsChanged()
                if observedVariant.isEnabled && !wasEnabled {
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

    /// Builds and tracks a native single-stage `CollabChannelStageView` for a top-page tab key.
    public func makeView(for key: String) -> NSView {
        let view = CollabChannelStageView(store: store)
        views[key] = view
        return view
    }

    /// Releases a closed top-page view cleanly.
    public func releaseView(for key: String) {
        views.removeValue(forKey: key)
    }

    /// Opens the main-area Channel/Thread + Chief chat stage in the active window.
    public func showPage() {
        callbacks.showCollabPage()
    }

    /// Leaves the active window's top page cleanly (restoring the active workspace's existing panes).
    public func leavePage() {
        callbacks.leaveTopPage()
    }

    /// Sets or reads the active window's primary sidebar width (used for narrow/wide captures).
    @discardableResult
    public func setSidebarWidth(_ width: CGFloat?) -> CGFloat? {
        callbacks.setSidebarWidth(width)
    }

    /// Re-renders all mounted stages and primary-sidebar headers synchronously (used by deterministic captures).
    public func renderNow() {
        notifySidebarsChanged()
        for view in views.values { view.renderNow() }
    }

    /// Shows or hides the explicit share remote workspace sheet on mounted stages.
    public func setShareSheetVisible(_ visible: Bool) {
        for view in views.values { view.setShareSheetVisible(visible) }
    }

    /// Overrides enabled state / sidebar variant and/or test endpoint (DEBUG verification only).
    public func setDebugOverride(
        enabled: Bool?,
        variant: CollabSidebarVariant? = nil,
        baseURL: URL? = nil,
        auth: CollabAuthContext? = nil
    ) {
        debugEnabledOverride = enabled
        debugVariantOverride = variant
        previewVariant = nil
        explicitBaseURLOverride = baseURL
        explicitAuthOverride = auth
        if let baseURL { CmuxEgress.allowNamed(baseURL) }
        store.setSidebarVariant(activeVariant)
        notifySidebarsChanged()
    }

    internal func registerSidebarBinding(
        header: CollabSidebarTeamHeaderView,
        sidebarView: SidebarView,
        onRefresh: @escaping @MainActor () -> Void
    ) {
        sidebarBindings.removeAll { $0.sidebarView == nil }
        sidebarBindings.append(SidebarBinding(header: header, sidebarView: sidebarView, onRefresh: onRefresh))
    }

    internal func notifySidebarsChanged() {
        sidebarBindings.removeAll { $0.sidebarView == nil }
        let snapshot = store.state
        for binding in sidebarBindings {
            binding.header?.update(state: snapshot)
            binding.sidebarView?.needsLayout = true
            binding.onRefresh()
        }
    }

    private func observeStoreForSidebars() {
        stateObservation = Task { [weak self, store] in
            var previousEnabled = store.state.isEnabled
            for await snapshot in ObservationStream({ store.state }) {
                guard let self else { return }
                let changedEnablement = snapshot.isEnabled != previousEnabled
                previousEnabled = snapshot.isEnabled
                guard snapshot.isEnabled || changedEnablement else { continue }
                self.notifySidebarsChanged()
            }
        }.owned()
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
        let nonEmptyName = name.flatMap { $0.isEmpty ? nil : $0 }
        let display = nonEmptyName ?? user.primaryEmail ?? user.id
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
