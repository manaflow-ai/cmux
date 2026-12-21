import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTabs
import CmuxNextHomeEngine
import CmuxNextTestSupport
import Foundation
import Testing

/// "A relaunch reopens exactly where the person was, Home included" (Leo). cmux#44491 moved
/// `home.start()` (whose connect observation sends `ensure_home`) after the launch's first frame,
/// and the restore can reach `FirstWorkspaceLaunch.create` before it: `awaitHomeEnsured` returns at
/// once with nothing in flight, Home is not known yet, and a tree of Home alone looks empty, so the
/// launch made a New Tab workspace and showed it instead of the saved front (fleet launch runs, 2 of
/// 3; later relaunches reopened that new workspace).
///
/// The boundary: the app's services on a real same-tree daemon. The first launch runs Home as the
/// app always did (ensured before its restore), sets the front, saves and quits keeping the daemon.
/// The relaunch holds Home back (the seam: this harness never calls `home.start()`, so the test
/// sends `ensure_home` itself, `HomeService.ensureHomeWorkspace`, the call `home.start()` makes on
/// connect) until the restore has ended, or has waited for Home for a few seconds, whichever is
/// first. The front window must show the saved workspace and tab, and no workspace may be made.
///
/// The same holds when the relaunch's `ensure_home` fails, so it names no Home (dev build
/// itp-setting-58: a Home-only relaunch made and focused a New Tab "workspace-1"): the restored
/// tree still lists Home, and the launch rule counts it (`launch::fresh_landing`, `home_listed`).
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(6)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct RelaunchBeforeHomeEnsuredTests {
    /// What the front window showed at quit.
    private struct Saved {
        var window: String
        var workspace: String
        var tab: String?
        var workspaces: Set<String>
    }

    /// How the relaunch's Home comes. `late`: its `ensure_home` is sent once the restore ended, or
    /// once it has run 3 s (a restore that waits for Home), as after #44491. `failed`: its
    /// `ensure_home` fails before the restore starts and names no Home, while the daemon is
    /// connected and could ensure Home (so the launch does not wait for one).
    private enum RelaunchHome { case late, failed }

    @Test(arguments: [NewTabTemplate.terminal, .minimal])
    func firstLaunchUsesSavedWorkStyleAndRelaunchReusesItsWorkspace(style: NewTabTemplate) async throws {
        try await Self.withDaemon { launcher in
            let first = try await Self.launch(launcher, home: nil, workStyle: style)
            var savedID: String?
            let seeded = await Self.capture {
                let workspace = try #require(first.windows.active?.content?.workspace)
                savedID = workspace.id
                #expect(!workspace.isAnyHome)
                #expect(first.daemon.store.workspaces.filter { !$0.isAnyHome }.count == 1)
                let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
                if style == .terminal {
                    #expect(tabs.contains { $0.kind == .pty })
                } else {
                    #expect(tabs.contains { first.agentTabs.isNewTabPage($0.id) })
                }
                await first.windows.prepareForTermination()
            }
            await Self.quit(first, endingDaemon: (try? seeded.get()) == nil)
            try seeded.get()

            let second = try await Self.launch(launcher, home: .late, workStyle: style)
            #expect(second.windows.active?.state.workspaceID == savedID)
            #expect(second.daemon.store.workspaces.filter { !$0.isAnyHome }.count == 1)
            await Self.quit(second, endingDaemon: true)
        }
    }

    /// A simulated sidebar notice starts on a workspace. Once the person
    /// chooses Chief, the next notice leaves their saved selection intact.
    @Test func sidebarNoticePreservesAnExplicitSelectionOfChief() async throws {
        try await Self.withDaemon { launcher in
            let before = try await Self.launch(launcher, home: nil, notice: true)
            var savedID: String?
            var selectedChief: String?
            let seeded = await Self.capture {
                let window = try #require(before.windows.active)
                let workspace = try #require(window.content?.workspace)
                #expect(!workspace.isAnyHome)
                #expect(window.state.workspaceID == workspace.id)
                #expect(window.state.page == nil)
                #expect(before.daemon.store.workspaces.filter { !$0.isAnyHome }.count == 1)
                savedID = workspace.id
                let home = try #require(before.home.homeWorkspace)
                selectedChief = home.id
                before.windows.select(home.id, in: window.state)
                window.showWorkspace(requested: home.id)
                #expect(window.state.workspaceID == home.id)
                await before.windows.prepareForTermination()
            }
            await Self.quit(before, endingDaemon: (try? seeded.get()) == nil)
            try seeded.get()
            let after = try await Self.launch(launcher, home: .late, notice: true)
            #expect(after.windows.active?.state.workspaceID == selectedChief)
            #expect(after.windows.active?.content?.workspace.id == selectedChief)
            #expect(after.daemon.store.workspaces.filter { !$0.isAnyHome }.map(\.id) == [savedID].compactMap { $0 })
            await Self.quit(after, endingDaemon: true)
        }
    }

    /// The saved front is a workspace of the person's own (a terminal tab).
    @Test func aRelaunchBeforeHomeIsEnsuredReopensTheSavedWorkspace() async throws {
        try await Self.relaunch(home: .late) { before in
            let window = try #require(before.windows.active)
            let workspace = try #require(await before.windows.createWorkspace(into: window.state.id))
            try await Self.until({ window.state.workspaceID == workspace && window.focusedPane?.currentTabKey != nil },
                                 report: { Self.report(before) })
        }
    }

    /// The saved front is Home, the person's only workspace (the case the fleet runs hit).
    @Test func aRelaunchBeforeHomeIsEnsuredReopensHome() async throws {
        try await Self.relaunch(home: .late) { try await Self.frontOnHomeAlone($0) }
    }

    /// The saved front is Home, the person's only workspace, and the relaunch's `ensure_home`
    /// fails (dev build itp-setting-58). Before the rule counted a listed Home, the tree of Home
    /// alone read as empty with no Home ensured, and the launch made a New Tab workspace and
    /// revealed it over the saved front.
    @Test func aRelaunchWhoseEnsureHomeFailedReopensHome() async throws {
        try await Self.relaunch(home: .failed) { try await Self.frontOnHomeAlone($0) }
    }

    /// The front window on Home, the tree's only workspace.
    private static func frontOnHomeAlone(_ before: AppServices) async throws {
        let window = try #require(before.windows.active)
        let home = try #require(before.home.homeWorkspace)
        try await until({ window.state.workspaceID == home.id }, report: { report(before) })
        try #require(before.daemon.store.workspaces.needsFirstWorkspace(leftover: [], home: before.home.homeWorkspaceID),
                     "fixture: Home is not the only workspace: \(report(before))")
    }

    /// First launch (Home ensured before restore, as the app did before #44491), `front` sets the
    /// front window, save and quit keeping the daemon; then a relaunch whose Home comes as `home` says, checked.
    private static func relaunch(home: RelaunchHome, front: (AppServices) async throws -> Void) async throws {
        try await withDaemon { launcher in
            let before = try await launch(launcher, home: nil)
            var saved: Saved?
            let seeded = await capture {
                try await front(before)
                let window = try #require(before.windows.active)
                saved = Saved(window: window.state.id, workspace: try #require(window.state.workspaceID),
                              tab: window.focusedPane?.currentTabKey, workspaces: Set(before.daemon.store.workspaces.map(\.id)))
                await before.windows.prepareForTermination()
                let records = await before.daemon.windowState?.document.windows ?? []
                #expect(records.contains { $0.id == window.state.id && !$0.isClosed }, "no open record for the front window: \(records.map(\.id))")
            }
            await quit(before, endingDaemon: (try? seeded.get()) == nil)
            try seeded.get()
            let front = try #require(saved)

            let after = try await launch(launcher, home: home)
            let restored = await capture {
                let window = try #require(after.windows.controller(for: front.window), "the front window did not come back: \(report(after))")
                #expect(window.state.workspaceID == front.workspace,
                        "the front window shows \(window.state.workspaceID ?? "nothing"), saved \(front.workspace): \(report(after))")
                if let tab = front.tab {
                    #expect(window.focusedPane?.currentTabKey == tab, "the front tab is \(window.focusedPane?.currentTabKey ?? "nil"), saved \(tab)")
                }
                let made = Set(after.daemon.store.workspaces.map(\.id)).subtracting(front.workspaces)
                #expect(made.isEmpty, "the relaunch made workspaces \(made.sorted())")
                #expect(after.windows.registry.value.recency.first == front.window,
                        "the front window is \(after.windows.registry.value.recency.first ?? "none"), was \(front.window)")
            }
            await quit(after, endingDaemon: true)
            try restored.get()
        }
    }

    /// The app's services on `launcher`'s daemon, once restore ended and Home is listed. No `home`
    /// (the first launch): `ensure_home` is in flight before the restore starts. Else as
    /// ``RelaunchHome`` says.
    private static func launch(_ launcher: DaemonLauncher, home: RelaunchHome?, notice: Bool = false,
                               workStyle: NewTabTemplate? = nil) async throws -> AppServices {
        _ = NSApplication.shared
        var environment = AppEnvironment.current([:])
        environment.offersWorkStyle = notice
        // In the notice test no sidebar snapshot exists on disk. The live daemon's
        // saved windows must still win on relaunch.
        environment.needsInitialWorkspace = notice || (workStyle != nil && home == nil)
        let services = AppServices(environment: environment)
        if let workStyle {
            services.agentTabs.localHost = AgentSessionRef.host(installID: "workspace-launch")
            let file = FileManager.default.temporaryDirectory.appending(path: "launch-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            try JSONSerialization.data(withJSONObject: ["tabs": ["newTabTemplate": workStyle.rawValue]]).write(to: file)
            let settings = SettingsController(registry: services.registry, design: DesignSettings(), fileURL: file,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            await settings.reload()
            services.settings = settings
        }
        services.home.ensure.ensuresAtLaunch = true // as AppDelegate: the launch starts Home, maybe after its first frame
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        services.daemon.start {
            DaemonConnection(configuration: DaemonConnection.Configuration(terminalEnvironment: nil), endpointProvider: launcher.endpointProvider)
        }
        let local = services.machines.local
        do {
            switch home {
            case nil:
                try await until({ local.supports(DaemonCapability.workspaceKind.rawValue) && local.connection != nil }, within: .seconds(90))
                services.home.ensureHomeWorkspace(try #require(local.connection))
            case .failed:
                try await until({ local.supports(DaemonCapability.workspaceKind.rawValue) && local.connection != nil }, within: .seconds(90))
                // The app's own `ensure_home` (`HomeService.ensureHomeWorkspace`) on a connection that is not
                // connected: the request fails (`DaemonError.notConnected`) and takes the error branch, which
                // marks it answered with no Home named, as a daemon error or a dropped reply does.
                let unconnected = DaemonConnection(configuration: DaemonConnection.Configuration(terminalEnvironment: nil),
                                                   endpointProvider: launcher.endpointProvider)
                services.home.ensureHomeWorkspace(unconnected)
                try await until({ services.home.ensure.answered && !services.home.ensure.inFlight }, within: .seconds(30),
                                report: { services.home.homeWorkspaceStep })
                await unconnected.close()
                try #require(services.home.homeWorkspaceID == nil && services.home.homeWorkspaceStep.hasPrefix("failed"),
                             "fixture: ensure_home did not fail: \(services.home.homeWorkspaceStep)")
            case .late:
                break
            }
            services.windows.restoreWhenLoaded()
            if home == .late {
                var restoringSince: ContinuousClock.Instant?
                try await until({
                    if services.windows.restoring, restoringSince == nil { restoringSince = .now }
                    return services.windows.restored || restoringSince.map { ContinuousClock.now - $0 > .seconds(3) } == true
                }, within: .seconds(90), report: { report(services) })
                try #require(local.supports(DaemonCapability.workspaceKind.rawValue))
                services.home.ensureHomeWorkspace(try #require(local.connection))
            }
            try await until({ services.windows.restored && !services.windows.restoring && !services.windows.registry.isLaunching
                    && services.daemon.windowState != nil && services.home.homeWorkspace != nil && services.windows.active?.state.workspaceID != nil },
                            within: .seconds(90), report: { "\(services.home.homeWorkspaceStep); \(report(services))" })
            // A landing after the restore (FirstWorkspaceLaunch.land, a late create) has its turn; test-only wait.
            try? await Task.sleep(for: .seconds(1))
        } catch {
            await quit(services, endingDaemon: true)
            throw error
        }
        return services
    }

    private static func report(_ services: AppServices) -> String {
        let windows = services.windows.controllers.map { "\($0.state.id): ws \($0.state.workspaceID ?? "nil") tab \($0.focusedPane?.currentTabKey ?? "nil")" }
        let workspaces = services.daemon.store.workspaces.map { "\($0.id)(\($0.kind ?? "-"))" }
        return "windows [\(windows.joined(separator: ", "))] recency \(services.windows.registry.value.recency) workspaces \(workspaces) "
            + "home \(services.home.homeWorkspace?.id ?? "nil")"
    }

    private static func quit(_ services: AppServices, endingDaemon: Bool) async {
        services.closeWindowsForTest()
        guard let connection = services.daemon.connection else { return }
        services.daemon.shutdownConnection()
        await connection.close()
        if endingDaemon { _ = try? await connection.shutdownDaemon(endTerminals: true) }
    }

    private static func capture(_ body: () async throws -> Void) async -> Result<Void, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    private static func withDaemon(_ body: (DaemonLauncher) async throws -> Void) async throws {
        let binary = try #require(SameTreeDaemonBinary.url)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cn-rh-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = DaemonLauncher(
            configuration: .init(binary: binary, session: "cn-rh-\(UUID().uuidString.prefix(8).lowercased())",
                                 stateDirectory: root.appendingPathComponent("state")),
            environment: { ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "TERM": "xterm-256color"] })
        try await body(launcher)
    }

    private static func until(_ condition: () async throws -> Bool, within timeout: Duration = .seconds(20),
                              report: () async -> String = { "" }, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + timeout
        // test-poll: the condition spans AppKit windows and a daemon round trip with no single signal
        while !(try await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let met = try await condition()
        let detail = met ? "" : await report()
        try #require(met, "timed out: \(detail)", sourceLocation: sourceLocation)
    }
}
