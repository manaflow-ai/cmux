public import CmuxNextAgentPane
public import CmuxNextCloud
public import CmuxNextCompat
import CmuxNextDaemon
public import CmuxNextDaemonService
public import CmuxNextMobile
public import CmuxNextSettings
public import Foundation

extension IPhoneHostService {
    /// The mobile service phones and this Mac meet at: production for production sign-in, the dev
    /// Worker for development sign-in. `CMUX_NEXT_MOBILE_API_URL` (a launch variable; CMUX_NEXT_*
    /// survive the launch) points a Debug build at another one.
    nonisolated static let productionAPI = URL(string: "https://mobile-api.cmux.dev")
    nonisolated static let developmentAPI = URL(string: "https://cmux-mobile-api-dev.debussy.workers.dev")

    /// Hands the host what it needs from the app: the bundled hostd, the account's tokens,
    /// the app's daemon socket and acpmux, the chat roots, the computer name, and the
    /// `mobile.allowIPhoneConnections`, `mobile.siteDataHandoff` and `mobile.phoneFolderAccess` settings it follows.
    ///
    /// - Parameters:
    ///   - auth: The app's Stack session; tokens are read per request, never stored here.
    ///   - daemon: The app's local daemon; hostd splices phones to its socket.
    ///   - acpmuxHost: The agent tabs' acpmux host (started on first use).
    ///   - agentTabHost: This Mac's agent tab host (`install:<id>`), for agent tabs a phone creates.
    ///   - settings: The settings controller (the toggle and the chat roots).
    ///   - bundleID: The app's bundle id: hostd's state folder is per bundle.
    ///   - computerName: How phones list this Mac.
    ///   - processEnvironment: Read for the Debug-only overrides.
    ///   - acpmuxEnvironment: The app's acpmux, for the phones' approval keys (nil: none).
    ///   - chief: This app's Chief owner (session, and socket once connected), which hostd serves to phones.
    ///   - surfaceHosts: The app's streamed surfaces: phone tabs' simulators and the owner's Cloud desktops (nil: this Mac streams none).
    ///   - siteData: Reads a browser tab's cookies and site storage for Open on iPhone (nil: this build cannot,
    ///     and hostd never hears `mobile.siteDataHandoff`).
    public func wire(auth: CloudAuth, daemon: DaemonService,
                     acpmuxHost: @escaping @MainActor @Sendable () -> (any AgentPaneHostProviding)?,
                     acpmuxEnvironment: AcpmuxEnvironment? = nil,
                     agentTabHost: @escaping @MainActor () -> String? = { nil },
                     newChatPicks: @escaping @MainActor @Sendable () -> NewChatPicks = { NewChatPicks() },
                     chief: (@MainActor () async -> ChiefPlacement?)? = nil,
                     chiefConnection: (@MainActor @Sendable () -> ObjectIdentifier?)? = nil,
                     surfaceHosts: (any MobileHostSurfaceHosting)? = nil,
                     cloudLinks: (@Sendable () async -> MobileHostCloudLinks)? = nil,
                     siteData: (@Sendable (MobileHostSiteDataRequest) async throws -> MobileHostSiteData)? = nil,
                     settings: @escaping @MainActor @Sendable () -> SettingsController?,
                     bundleID: String?, computerName: @escaping @Sendable () async -> String,
                     processEnvironment: [String: String] = ProcessInfo.processInfo.environment) {
        // A failed runtime Cloud selection is inert: do not pair the phone host
        // with a development mobile API or reuse production pairing state.
        guard !auth.configuration.apiBaseURL.isFileURL else { return }
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/cmux-mobile-host", isDirectory: false)
        // Debug builds may point at another hostd or service; a release build never does.
        #if DEBUG
        let override = processEnvironment["CMUX_NEXT_MOBILE_HOST_BIN"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let serviceOverride = processEnvironment["CMUX_NEXT_MOBILE_API_URL"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
        // The name phones list this Mac by (the multimac rig gives two Macs one name: a
        // name must never make the phone treat them as one).
        let nameOverride = processEnvironment["CMUX_NEXT_MOBILE_DEVICE_NAME"].flatMap { $0.isEmpty ? nil : $0 }
        #else
        let override: URL? = nil
        let serviceOverride: URL? = nil
        let nameOverride: String? = nil
        #endif
        let instanceLabel = BuildIdentity(bundle: .main).instanceLabel
        let executable = [override, bundled].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        // Each Worker accepts only its own sign-in project's tokens.
        guard let base = Self.mobileBase(override: serviceOverride, selected: auth.configuration.runtimeSelection?.mobileOrigin,
                                         production: auth.configuration.isProductionAuth) else { return }
        let stateRoot = Self.stateRoot(applicationSupport: DaemonLauncher.applicationSupportDirectory(), bundleID: bundleID)
        let state = MobileHostStateDirectory(parent: auth.configuration.runtimeSelection?.storageNamespace.map {
            stateRoot.appendingPathComponent($0, isDirectory: true)
        } ?? stateRoot).resolve()
        // The phone's browser tabs stream from this build's own remote browser host
        // (Contents/Helpers, every configuration on arm64).
        let browserHosts: (any MobileHostBrowserHosting)? = IPhoneBrowserHosts.available()
            ? IPhoneBrowserHosts(workRoot: state.appendingPathComponent("browser", isDirectory: true)) : nil
        follow { settings()?.snapshot.mobile.allowIPhoneConnections ?? false }
        followingSwitches?.cancel()
        // task-owner: lives as long as the app (stop() cancels it); the supervisor replays both switches to each hostd launch
        followingSwitches = supervisor.followSwitches(of: settings)
        standby.follow({ settings()?.snapshot.mobile.startFromPhone ?? false }, host: self)
        followingAutoApprove?.cancel()
        // task-owner: lives as long as the app (stop() cancels it); one pass each time the setting turns on
        followingAutoApprove = Task { [weak self] in
            for await on in ObservationStream({ settings()?.snapshot.mobile.autoApprovePhones ?? false }) where on {
                self?.autoApproveWaiting()
            }
        }
        defer {
            followDaemonColdStart()
            if let chiefConnection { chiefFollow.follow(chiefConnection) { [weak self] in if let self { await chiefFollow.send(dependencies?.chief, to: supervisor) } } }
            followWorkspaceFolders()
            followBrowserWorkspaceSource()
            followNewChatPicks()
        }
        followAccount { Self.account(of: auth, signedIn: auth.isSignedIn) }
        servesPhones = executable != nil
        wireRemoteControl(auth: auth, settings: settings)
        dependencies = Dependencies(
            executable: executable,
            baseURL: base,
            stackProjectID: auth.configuration.stackProjectID,
            buildSpace: auth.configuration.buildSpace,
            stateDirectory: state,
            keychainName: MobileHostPairedStore.sealName(bundleID: bundleID ?? "com.cmuxterm.app.next",
                                                         storageNamespace: auth.configuration.runtimeSelection?.storageNamespace),
            pairingSealName: MobileHostPairedStore.sealName(bundleID: bundleID ?? "com.cmuxterm.app.next",
                                                            storageNamespace: auth.configuration.runtimeSelection?.storageNamespace,
                                                            adHocCode: MobileHostPairedStore.adHocCodeIdentity()),
            accessToken: { force in
                if force { return try await auth.coordinator.forceRefreshAccessToken() }
                return try await auth.tokens().access
            },
            daemonSocket: { [weak daemon] in
                guard let daemon else { throw DaemonError.notConnected }
                do {
                    return try await daemon.endpoint().socketPath
                } catch DaemonError.endpointBlocked(let reason) {
                    throw DaemonSocketBlocked(reason: reason)
                }
            },
            daemonColdStart: { [weak daemon] in
                guard let daemon else { return IPhoneHostDaemonColdStart() }
                return IPhoneHostDaemonColdStart(
                    firstConnectionPending: daemon.connection == nil && daemon.startup == .connecting && !daemon.policyBlock.isBlocked,
                    expectedSocket: daemon.expectedSocket, restoringMs: daemon.recovery.restoring?.waitedMs,
                    connected: daemon.connection != nil)
            },
            acpmux: {
                guard let host = await acpmuxHost(),
                      let connection = try? await host.handshake(sessionId: nil).connection,
                      connection.remote == nil else { return nil }
                return (connection.url, connection.dashboardToken)
            },
            fileRoots: {
                guard let chats = settings()?.chatSettings else { return [] }
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                return (chats.roots + chats.managedRoots).map { $0.hasPrefix("~/") ? home + $0.dropFirst() : $0 }
            },
            workspaces: { [weak daemon] in daemon?.store.workspaces ?? [] },
            agentTabHost: agentTabHost,
            newChatPicks: newChatPicks,
            // Each build is its own device on the phone: the Stable lane by the computer's name
            // alone, every other build with its lane (`MacBook Pro (NIGHTLY)`), so two builds on one
            // Mac read apart. The rig's override is used as given.
            computerName: {
                if let nameOverride { return nameOverride }
                return MobileHostDeviceName(computer: await computerName(), label: instanceLabel).value
            },
            acpmuxEnvironment: acpmuxEnvironment,
            browserHosts: browserHosts,
            surfaceHosts: surfaceHosts,
            siteData: siteData,
            standby: .app(bundleID: bundleID),
            cloudLinks: cloudLinks ?? { MobileHostCloudLinks() },
            pairingSeed: IPhonePairingSeed.fromEnvironment(processEnvironment),
            devAutoApprove: IPhoneDevAutoApprove.fromLaunch(environment: processEnvironment),
            autoApprovePhones: { settings()?.snapshot.mobile.autoApprovePhones ?? false },
            macDevTag: IPhoneDevAutoApprove.macDevTag(),
            chief: chief
        )
    }

    /// The account hostd registers under: the selected team, else the personal space; nil while signed out.
    public static func account(of auth: CloudAuth, signedIn: Bool) -> Account? {
        guard signedIn, let user = auth.user else { return nil }
        let team = auth.teamID
        return Account(
            userID: user.id, teamID: MobileHostLaunch.teamID(selected: team, userID: user.id),
            teamName: team.flatMap { id in auth.teams.first { $0.id == id }?.displayName },
            email: user.primaryEmail)
    }

    /// hostd's state folder before the Cloud namespace: `<Application Support>/<folder>`, the bundle id's folder
    /// (``BuildIdentity/stateFolderName(for:)`` of `build`, this process's by default), so two DEV copies never
    /// share a phone pairing.
    /// The mobile service this launch meets: a Debug launch's `CMUX_NEXT_MOBILE_API_URL` first (every launch has a
    /// runtime selection, so an override behind it never took effect), then the selected backend's, then the default.
    nonisolated static func mobileBase(override: URL?, selected: URL?, production: Bool) -> URL? {
        override ?? selected ?? (production ? productionAPI : developmentAPI)
    }

    public nonisolated static func stateRoot(applicationSupport: URL, bundleID: String?,
                                             build: BuildIdentity = BuildStatePaths.current.build) -> URL {
        applicationSupport.appendingPathComponent(build.stateFolderName(for: bundleID) ?? "com.cmuxterm.app.next", isDirectory: true)
    }
}
