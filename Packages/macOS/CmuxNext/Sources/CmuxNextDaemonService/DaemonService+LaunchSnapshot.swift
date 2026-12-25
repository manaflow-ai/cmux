import CmuxNextAgentPane
import CmuxNextCompat
public import CmuxNextControl
public import CmuxNextDaemon
import CmuxNextFirstPartyPages
public import Foundation
import os

// The launch snapshot (`launch-snapshot-v1`, plans/cmux-next/cmux-tui-contract.md):
// the last layout drawn before the first connection, then replaced in place;
// and the first connect begun in `main` with the remembered daemon socket.
extension DaemonService {
    /// Applies the daemon's launch snapshot as a provisional tree, so the
    /// first frame shows the last layout instead of the connecting state.
    /// `snapshot` was read and decoded off the main thread (`LaunchSnapshot.saved`, started in `main`): this
    /// runs on the main actor before the first window, and the file grows with the session (51 ms to read and
    /// decode at 826 workspaces), so it never goes to the disk here. Nil (no file, a stale or unreadable one)
    /// or the snapshot of another session shows nothing.
    func showLaunchSnapshot(_ snapshot: LaunchSnapshot?, session: String) {
        // The remembered path (the defaults, no disk read) gives the slow request log its folder before the
        // first handshake; `rememberLaunchSnapshot` gives it again at each handshake.
        if let path = launchSnapshotLocation.path(session: session) { noteSessionFolder(ofLaunchSnapshot: path) }
        guard let snapshot, snapshot.session == session else { return }
        launchRecordedRegistryID = snapshot.knownRegistryID
        store.applyProvisional(snapshot: snapshot.tree)
        launchSnapshotWindows = snapshot.windows
        launchSnapshotRegistryID = snapshot.tree.registryID
        receiveLaunchSnapshotSidebarDoc(snapshot.sidebarDoc)
        Self.launchMark("launch_snapshot_applied")
    }

    /// Keeps the launch snapshot's sidebar document for the sidebar document's start, or hands it to the one
    /// that started already (`onLaunchSnapshotSidebarDoc`), so the first window's sidebar draws the document
    /// (its pins and top items in the list) in its first frame rather than moving them there when the daemon answers.
    func receiveLaunchSnapshotSidebarDoc(_ data: Data?) {
        guard let data, let take = onLaunchSnapshotSidebarDoc else {
            launchSnapshotSidebarDoc = data
            return
        }
        onLaunchSnapshotSidebarDoc = nil
        launchSnapshotSidebarDoc = nil
        take(data)
    }

    /// Calls `take` once with the launch snapshot's sidebar document: now when the snapshot was applied already,
    /// else when it is (`receiveLaunchSnapshotSidebarDoc`). Never without a document.
    public func whenLaunchSnapshotSidebarDoc(_ take: @escaping @MainActor (Data) -> Void) {
        guard let data = launchSnapshotSidebarDoc else { onLaunchSnapshotSidebarDoc = take; return }
        launchSnapshotSidebarDoc = nil
        take(data)
    }

    /// Records the snapshot path the local daemon reported, for the next launch, and its registry id in this home's
    /// folder (`LaunchSnapshotLocation.recordRegistry`): the next launch draws only a snapshot of that registry.
    func rememberLaunchSnapshot(_ identity: DaemonIdentity) {
        guard let session = launchSnapshotSession, identity.session == session else { return }
        launchSnapshotLocation.record(identity.launchSnapshotPath, session: session)
        if let path = identity.launchSnapshotPath { noteSessionFolder(ofLaunchSnapshot: path) }
        if let registry = identity.registryID, registry != launchRecordedRegistryID {
            launchRecordedRegistryID = registry
            let location = launchSnapshotLocation
            // task-owner: none; a write of a few bytes that ends by itself, off the main thread (a file write blocks).
            Task.detached(priority: .utility) { location.recordRegistry(registry, session: session) }
        }
    }

    /// The daemon keeps its launch snapshot in its session folder: the app's slow request log goes beside the
    /// daemon's own (``SlowRequestLog``). Only a path is kept; the file is written off the main thread.
    private func noteSessionFolder(ofLaunchSnapshot path: String) {
        // `isDirectory: false`: without it Foundation examines the file system, here on the main thread.
        store.slowRequestLog?.setDirectory(URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent())
    }

    /// Prepares the launcher's files and signing metadata and begins the local daemon's first connect
    /// off the main actor. The app starts this alongside native service construction, after Cloud selection;
    /// `start(launch:… prestart:)` takes it over. Nil when the launcher cannot be made (the later `start`
    /// reports why). The caller owns the preparation task and cancels it at Quit; if cancelled after
    /// preparation, the caller cancels the returned attempt instead of starting the service.
    /// A tagged DEV build first starts its reaper, which ends every helper of the build once this
    /// process exits, however it exits (DevBuildReaper).
    public nonisolated static func prestart(launch: LaunchIdentity, terminalEnvironment: [String: String],
                                     terminalEnvironmentProvider: @escaping @Sendable () async -> [String: String],
                                     resolvesShellIntegration: Bool = false,
                                     echoesPlacementShift: Bool = false, secondCopy: Bool = false) -> Task<DaemonPrestart?, Never> {
        DevBuildReaper.current()?.start()
        // task-owner: AppDelegate.finishLaunching awaits this task and forwards cancellation from cloudBootstrap.
        return Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil }
            DaemonLaunchTimings.shared.mark("daemon.prepare_start")
            defer { DaemonLaunchTimings.shared.mark("daemon.prepare_end") }
            // App health's sink for the attempt; `start` forwards it to the service's own.
            let health = DaemonHealthSink()
            guard let launcher = try? DaemonLauncher.forApp(build: launch.build,
                                                    terminalEnvironment: terminalEnvironment,
                                                    daemonEnvironment: daemonEnvironment(build: launch.build),
                                                    webSocketPageOrigins: pageOrigins, health: health, secondCopy: secondCopy), !Task.isCancelled else { return nil }
            return DaemonPrestart(launcher: launcher, configuration: launcher.handingOffIncompatibleOwners(localConfiguration(
                terminalEnvironment: terminalEnvironmentProvider, resolvesShellIntegration: resolvesShellIntegration,
                installKey: launcher.configuration.installKey, echoesPlacementShift: echoesPlacementShift,
                requestLatency: newRequestLatency(), slowRequestLog: SlowRequestLog(), health: health)))
        }
    }

    nonisolated static func daemonEnvironment(build: BuildIdentity) -> [String: String] {
        firstPartyAppsEnvironment.merging(AcpmuxEnvironment.daemonRouteEnvironment(build: build)) { _, route in route }
    }

    /// What the local daemon's supervisor needs from this app at launch: the
    /// first-party app packages shipped in the app bundle (its default apps) and the App Store
    /// packages in `AppPlatform/store` (`CMUX_APPS_DIRS`). The daemon puts cmux's own store apps
    /// (`cmux/` ids: the clock, weather, calendar and to-do widgets) on Discover and the SDK samples
    /// on the developers-only Examples shelf (apps/store.rs `Shelf`; Leo, 2026-11-16: "stop shipping
    /// these into the app store if they're busted").
    /// Also the page bundle the daemon serves on its loopback listener (`CMUX_TUI_PAGES_DIR`,
    /// cmux-tui spec/transports.md "App listener and page files").
    /// Plus the app's diagnostic launch knobs under the daemon's names (``DaemonDiagnosticKnobs``).
    nonisolated static var firstPartyAppsEnvironment: [String: String] {
        var environment = ["CMUX_APPS_FIRST_PARTY_DIR": DaemonAppPlatformBundle.firstParty.path,
                           // App Store packages: cmux's store apps on Discover, samples under Examples.
                           "CMUX_APPS_DIRS": DaemonAppPlatformBundle.storeExamples.path]
        if let pages = pageBundleDirectory { environment["CMUX_TUI_PAGES_DIR"] = pages.path }
        let process = ProcessInfo.processInfo.environment
        environment.merge(DaemonDiagnosticKnobs(processEnvironment: process).daemonEnvironment) { own, _ in own }
        // The settings file the app reads, when a launch names another than the default
        // (`CMUX_NEXT_CONFIG_FILE`, a DEV build's own or a test launch's): the daemon's settings owner, the
        // file's one writer, then serves the same file (settings-react.md section 7, item 1). With it the
        // DEV build's other files (BuildStatePaths: customize, automations, host budget). A captured
        // login environment would not carry them.
        environment.merge(BuildStatePaths.childEnvironment(from: process)) { _, file in file }
        return environment
    }

    /// The page origins the daemon's loopback listener admits: every first-party page of the app
    /// (`cmux-page://cmux.home-channels`, `cmux-page://cmux.history`, ...; cx-hnmbt.2, cx-hnmbt.10),
    /// so each can open its own daemon WebSocket and gets its page id from its Origin. No other
    /// origin.
    nonisolated static var pageOrigins: [String] { FirstPartyPages.origins }
    /// The origin an owner without `ws-listen-origins-v1` gets on `ws-listen`: the Channels page,
    /// the app's one WebSocket client before cx-hnmbt.10.
    nonisolated static let channelsPageOrigin = "cmux-page://cmux.home-channels"

    /// `pages/` of the CmuxNextPages resource bundle inside this app (built by
    /// build-pages-web.sh), nil when it is not there (tests, a bare binary).
    nonisolated static var pageBundleDirectory: URL? {
        guard let resources = Bundle.main.resourceURL,
              let bundle = Bundle(url: resources.appending(path: "CmuxNext_CmuxNextPages.bundle")),
              let pages = bundle.resourceURL?.appending(path: "pages", directoryHint: .isDirectory),
              FileManager.default.fileExists(atPath: pages.appending(path: "home-channels/index.html").path)
        else { return nil }
        return pages
    }

    /// The local daemon's connection configuration, for the first connect
    /// begun in `main` (`prestart`) and for the connections after it.
    nonisolated static func localConfiguration(terminalEnvironment: (@Sendable () async -> [String: String])?,
                                               resolvesShellIntegration: Bool, installKey: FrontendInstallKey?,
                                               echoesPlacementShift: Bool, retryWake: RetryWake? = nil,
                                               requestLatency: DaemonRequestLatency? = nil,
                                               slowRequestLog: SlowRequestLog? = nil,
                                               health: DaemonHealthSink? = nil) -> DaemonConnection.Configuration {
        // sessionEvents: the state resources (closed history, workspace status,
        // tab records) come only through session.events (nxdog50).
        var configuration = DaemonConnection.Configuration(retryWake: retryWake, terminalEnvironment: terminalEnvironment,
                                                           resolvesShellIntegration: resolvesShellIntegration, sessionEvents: true,
                                                           clientHello: ClientHelloIdentity(installKey: installKey))
        // A stopped or wedged owner keeps its socket open: only the heartbeat
        // shows it not connected (cx-jniyz.4).
        configuration.localHeartbeat = true
        // The reconnect starts the daemon itself (`server ensure`): it never waits for an event only, since a
        // start that failed for a full disk gets none when the space comes back (restore fuzz h2).
        configuration.retry = .localReconnect
        configuration.echoesPlacementShift = echoesPlacementShift
        configuration.requestLatency = requestLatency
        configuration.slowRequestLog = slowRequestLog
        configuration.health = health
        return configuration
    }

    /// A daemon-request probe for the local connection in Debug and bench builds (`debug.daemon_requests`
    /// reads it); nil in Release, which registers no debug method and so records nothing.
    nonisolated static func newRequestLatency() -> DaemonRequestLatency? {
        #if DEBUG || CMUX_BENCH_HOOKS
        DaemonRequestLatency()
        #else
        nil
        #endif
    }

    /// Records the local daemon's socket for the next launch
    /// (`DaemonSocketMemory`), so it connects without `server status`.
    func rememberSocket(_ identity: DaemonIdentity, connection: DaemonConnection) async {
        guard let session = launchSnapshotSession, identity.session == session,
              let path = await connection.endpoint?.socketPath else { return }
        DaemonSocketMemory().record(path, session: session)
    }

    /// Waits for the first connection (or for startup to give up): an event,
    /// not a retry, so terminals drawn from the snapshot attach at once.
    public func firstConnection() async {
        await withCheckedContinuation { connectionWaiters.append($0) }
    }

    /// The connection, waiting for the first one only while startup runs and still tries (a cold launch); nil
    /// once startup gave up, for a service never started, and after a teardown. Those resume no later waiter, so
    /// this never waits on them.
    public func connectionOnceStarted() async -> DaemonConnection? {
        if connection == nil, isStarting, startup == .connecting { await firstConnection() }
        return connection
    }

    func resumeConnectionWaiters() {
        let waiters = connectionWaiters
        connectionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

/// Locates `AppPlatform/{first-party,store}` inside `CmuxNext_CmuxNextApps.bundle` without linking `CmuxNextApps`.
private nonisolated enum DaemonAppPlatformBundle {
    private static var root: URL {
        let name = "CmuxNext_CmuxNextApps.bundle"
        let candidates = [
            Bundle.main.resourceURL?.appending(path: name),
            Bundle.main.bundleURL.appending(path: name),
            Bundle(for: DaemonService.self).resourceURL?.appending(path: name),
            Bundle(for: DaemonService.self).bundleURL.deletingLastPathComponent().appending(path: name),
        ].compactMap { $0 }
        let bundle = candidates.lazy.compactMap(Bundle.init(url:)).first
        let base = bundle?.resourceURL ?? bundle?.bundleURL ?? (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
        return base.appending(path: "AppPlatform", directoryHint: .isDirectory)
    }

    static var firstParty: URL { root.appending(path: "first-party", directoryHint: .isDirectory) }
    static var storeExamples: URL { root.appending(path: "store", directoryHint: .isDirectory) }
}
