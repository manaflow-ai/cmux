import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Lifecycle audit part 6, app update and relaunch (docs/lifecycle/app-update-relaunch.md, steps 4 to 7). Leo
/// (2026-11-30): "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody".
///
/// The whole journey in one run, on a real same-tree daemon that outlives the app, as an update's relaunch does:
/// the person changes two settings, lays out two windows with a split in each, and leaves the focus on the older
/// pane of the second window, which is in front. The app quits through the quit path's flush and a new launch
/// connects to the same daemon, reading the settings file before its first window as `AppDelegate` does. Then:
/// - the saved layout comes back unchanged: every window at its frame, on its workspace, with the same split tree
///   (pane ids, directions, ratios) and the same tabs in each pane;
/// - the focus is back on the same window (front) and the same pane in each window;
/// - each changed setting is in effect on the first frame: the values read when the first window's content
///   appeared are the changed ones, with no reload or relaunch after it.
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(6)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct UpdateRelaunchJourneyTests {
    /// What one window showed before the quit.
    private struct Saved {
        var id: String
        var frame: CGRect
        var workspace: String
        var layouts: [LayoutNode]
        var tabs: [String: [String]]
        var focusedPane: String
    }

    /// The settings as one launch's first frame read them.
    private struct FirstFrame: Equatable {
        var window: String
        var inactiveWindowDim: Double
        var animationSpeed: MotionSpeed
    }

    /// One launch: the app's services and its settings controller.
    private struct Launch {
        let services: AppServices
        let settings: SettingsController
    }

    private static let dim = 0.35
    private static let speed = MotionSpeed.normal

    @Test func anUpdateRelaunchBringsBackTheLayoutTheFocusAndTheSettings() async throws {
        let design = DesignSettings.shared
        let was = (dim: design.inactiveWindowDim, speed: design.animationSpeed)
        defer { design.inactiveWindowDim = was.dim; design.animationSpeed = was.speed }
        try await Self.withDaemon { launcher, config in
            let before = try await Self.launch(launcher, config: config)
            var saved: [Saved] = []
            var front = ""
            let seeded = await Self.capture {
                let services = before.services
                // The person changes two settings before the update; both are in effect at once in this launch.
                try #require(before.settings.snapshot.inactiveWindowDim != Self.dim && before.settings.snapshot.animationSpeed != Self.speed,
                             "setup: the changed values are already the defaults")
                try await before.settings.setSettings([(["appearance", "inactiveWindowDim"], .number(Self.dim)),
                                                       (["ui", "animationSpeed"], .string(Self.speed.rawValue))], by: .user)
                try await Self.until({ design.inactiveWindowDim == Self.dim && design.animationSpeed == Self.speed },
                                     report: { "dim \(design.inactiveWindowDim), speed \(design.animationSpeed)" })

                // Window 1: the launch window, split right; the focus stays on the new pane (the split's own choice).
                let frames = Self.frames()
                let first = try #require(services.windows.active)
                try #require(first.window).setFrame(frames[0], display: true)
                let firstNew = try await Self.splitRight(services, in: first)
                try await Self.until({ first.workspaceContent?.focus.state.pane == firstNew },
                                     report: { "window 1 focus \(String(describing: first.workspaceContent?.focus.state.pane)), new pane \(firstNew)" })

                // Window 2: a new window, split right, then the focus back on its older pane: a restore that only
                // focused the newest pane would miss it. The person last used this window: it is in front.
                let secondID = UUID().uuidString.lowercased()
                let secondWorkspace = try #require(await services.windows.createWorkspace(into: secondID, frame: frames[1]))
                try await Self.until({ services.windows.controller(for: secondID)?.workspaceContent?.workspace.id == secondWorkspace
                    && Self.confirmedPanes(services.windows.controller(for: secondID)) == 1 },
                                     report: { Self.report(services, [secondID]) })
                let second = try #require(services.windows.controller(for: secondID))
                let older = try #require(second.workspaceContent?.panes.values.first)
                _ = try await Self.splitRight(services, in: second)
                let content = try #require(second.workspaceContent)
                PaneHandlers.focus(older.layoutPaneID, in: content)
                try await Self.until({ content.focus.state.pane == older.paneKey },
                                     report: { "window 2 focus \(String(describing: content.focus.state.pane)), older pane \(older.paneKey)" })
                try #require(second.window).makeKeyAndOrderFront(nil)
                services.windows.didActivate(second)
                front = second.state.id

                for controller in [first, second] { saved.append(try Self.saved(services, controller)) }
                #expect(saved.allSatisfy { $0.layouts.flatMap(\.paneIDs).count == 2 }, "each window has its split: \(saved.map(\.layouts))")
                await services.windows.prepareForTermination()
                let records = await services.daemon.windowState?.document.windows ?? []
                for window in saved {
                    let record = records.first { $0.id == window.id && !$0.isClosed }
                    #expect(record != nil, "window \(window.id) has no open record: \(records.map(\.id))")
                    #expect(record?.focusedPane == window.focusedPane, "window \(window.id) saved focus \(String(describing: record?.focusedPane)), was \(window.focusedPane)")
                }
            }
            await Self.quit(before, endingDaemon: (try? seeded.get()) == nil)
            try seeded.get()

            // The update's relaunch: a fresh process starts with the defaults in memory, as a new build does.
            design.inactiveWindowDim = was.dim
            design.animationSpeed = was.speed
            var firstFrame: FirstFrame?
            let after = try await Self.launch(launcher, config: config) { services in
                services.windows.onContentDidAppear = { controller in
                    guard firstFrame == nil else { return }
                    firstFrame = FirstFrame(window: controller.state.id, inactiveWindowDim: design.inactiveWindowDim, animationSpeed: design.animationSpeed)
                }
            }
            let restored = await Self.capture {
                let services = after.services
                // Settings: in effect on the first frame, read from the file once, before the first window.
                let seen = try #require(firstFrame, "no window's content appeared")
                #expect(seen.inactiveWindowDim == Self.dim, "the first frame drew with inactive dim \(seen.inactiveWindowDim), set \(Self.dim)")
                #expect(seen.animationSpeed == Self.speed, "the first frame ran with animation speed \(seen.animationSpeed), set \(Self.speed)")
                #expect(after.settings.snapshot.inactiveWindowDim == Self.dim && after.settings.snapshot.animationSpeed == Self.speed,
                        "the relaunch's settings read \(after.settings.snapshot.inactiveWindowDim), \(after.settings.snapshot.animationSpeed)")

                // Layout: every window back with its tree and its tabs, every pane live.
                try await Self.until({
                    saved.allSatisfy { window in
                        guard let controller = services.windows.controller(for: window.id) else { return false }
                        return controller.window?.isVisible == true && controller.workspaceContent?.workspace.id == window.workspace
                            && Self.confirmedPanes(controller) == window.layouts.flatMap(\.paneIDs).count
                    } && services.windows.deferredWindows.isEmpty
                }, within: .seconds(60), report: { Self.report(services, saved.map(\.id)) })
                #expect(services.windows.controllers.count == saved.count, "\(Self.report(services, saved.map(\.id)))")
                for window in saved {
                    let controller = try #require(services.windows.controller(for: window.id), "window \(window.id) did not come back")
                    let now = try Self.saved(services, controller)
                    #expect(now.frame == window.frame, "window \(window.id) frame \(now.frame), saved \(window.frame)")
                    #expect(now.workspace == window.workspace, "window \(window.id) shows \(now.workspace), saved \(window.workspace)")
                    #expect(now.layouts == window.layouts, "window \(window.id) tree \(now.layouts), saved \(window.layouts)")
                    #expect(now.tabs == window.tabs, "window \(window.id) tabs \(now.tabs), saved \(window.tabs)")
                }

                // Focus: the same window in front, the same pane focused in each window.
                #expect(services.windows.registry.value.recency.first == front,
                        "the front window is \(String(describing: services.windows.registry.value.recency.first)), was \(front)")
                #expect(seen.window == front, "the first window drawn is \(seen.window), the front one was \(front)")
                for window in saved {
                    let content = services.windows.controller(for: window.id)?.workspaceContent
                    try await Self.until({ content?.focus.state.pane == window.focusedPane },
                                         report: { "window \(window.id) focus \(String(describing: content?.focus.state.pane)), saved \(window.focusedPane)" })
                }
            }
            await Self.quit(after, endingDaemon: true)
            try restored.get()
        }
    }

    /// Splits `controller`'s focused pane to the right with a terminal; returns the new pane's key once the daemon
    /// confirmed it.
    private static func splitRight(_ services: AppServices, in controller: WindowController) async throws -> String {
        try #require(controller.window).makeKeyAndOrderFront(nil)
        services.windows.didActivate(controller)
        try await until({ services.windows.active === controller }, report: { "the window to split is not active: \(report(services, [controller.state.id]))" })
        let content = try #require(controller.workspaceContent)
        let before = Set(content.panes.keys)
        var terminal = ActionInvocation(origin: .user)
        terminal.opensTerminal = true
        try #require(services.registry.perform("splitRight", invocation: terminal), "the split was refused")
        @MainActor func made() -> PaneController? {
            content.panes.values.first { !before.contains($0.layoutPaneID) && confirmed($0) }
        }
        try await until({ made() != nil && confirmedPanes(controller) == before.count + 1 },
                        report: { "no confirmed pane after the split: \(report(services, [controller.state.id]))" })
        return try #require(made()).paneKey
    }

    /// A pane the daemon made (no stand-in) with a terminal it confirmed.
    private static func confirmed(_ pane: PaneController) -> Bool {
        pane.pane.handle.rawValue < ProvisionalPane.firstHandle
            && pane.pane.tabs.contains { $0.kind == .pty && !ProvisionalTab.isProvisional(surface: $0.surface) }
    }

    private static func confirmedPanes(_ controller: WindowController?) -> Int {
        controller?.workspaceContent?.panes.values.filter(confirmed).count ?? 0
    }

    /// What `controller` shows now, in the terms the relaunch must keep.
    private static func saved(_ services: AppServices, _ controller: WindowController) throws -> Saved {
        let workspace = try #require(controller.state.workspaceID, "window \(controller.state.id) shows no workspace")
        let model = try #require(services.daemon.store.workspaces.first { $0.id == workspace }, "workspace \(workspace) is not in the store")
        let panes = controller.workspaceContent?.panes.values.map { $0 } ?? []
        let tabs = Dictionary(panes.map { ($0.paneKey, $0.pane.tabs.map { "\($0.kind):\($0.id)" }) }, uniquingKeysWith: { first, _ in first })
        return Saved(id: controller.state.id, frame: try #require(controller.window).frame, workspace: workspace,
                     layouts: model.screens.map(\.layout), tabs: tabs, focusedPane: controller.workspaceContent?.focus.state.pane ?? "")
    }

    private static func report(_ services: AppServices, _ ids: [String]) -> String {
        let windows = ids.map { id -> String in
            guard let controller = services.windows.controller(for: id) else {
                return "\(id): no controller, open \(services.windows.registry.value.openWindows.map(\.id))"
            }
            let panes = controller.workspaceContent?.panes.values.map { "\($0.paneKey) handle \($0.pane.handle.rawValue) tabs \($0.pane.tabs.map(\.kind))" } ?? []
            return "\(id): visible \(controller.window?.isVisible ?? false) frame \(controller.window?.frame ?? .null) "
                + "ws \(controller.state.workspaceID ?? "nil") content \(controller.workspaceContent?.workspace.id ?? "nil") "
                + "focus \(controller.workspaceContent?.focus.state.pane ?? "nil") panes \(panes)"
        }
        return "controllers \(services.windows.controllers.map(\.state.id)) recency \(services.windows.registry.value.recency) "
            + "deferred empty \(services.windows.deferredWindows.isEmpty)\n" + windows.joined(separator: "\n")
    }

    /// Two frames inside the main screen's visible frame, apart from each other.
    private static func frames() -> [CGRect] {
        let visible = NSScreen.screens.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let size = CGSize(width: min(760, visible.width - 160), height: min(480, visible.height - 160))
        return (0..<2).map { index in
            CGRect(x: visible.minX + 40 + CGFloat(index) * 60, y: visible.minY + 40 + CGFloat(index) * 50,
                   width: size.width - CGFloat(index) * 40, height: size.height - CGFloat(index) * 30)
        }
    }

    /// The app on `launcher`'s daemon in `AppDelegate`'s order: the settings file read and applied, then the
    /// daemon, then the restore, which opens the first window. Returns once restore finished and a pane shows.
    private static func launch(_ launcher: DaemonLauncher, config: URL, configure: (AppServices) -> Void = { _ in }) async throws -> Launch {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let managed = FixedManagedPreferenceReader(ManagedPreferences())
        let read = SettingsController.readAtLaunch(fileURL: config, managedReader: managed)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, fileURL: config,
                                          managedReader: managed, managedWatchFiles: [], launch: read)
        settings.start()
        services.settings = settings
        configure(services)
        services.daemon.start {
            DaemonConnection(configuration: DaemonConnection.Configuration(terminalEnvironment: nil), endpointProvider: launcher.endpointProvider)
        }
        services.windows.restoreWhenLoaded()
        let launch = Launch(services: services, settings: settings)
        do {
            try await until({ services.windows.restored && !services.windows.restoring && !services.windows.registry.isLaunching
                    && services.daemon.windowState != nil && services.windows.active?.workspaceContent?.panes.isEmpty == false },
                            within: .seconds(90))
        } catch {
            await quit(launch, endingDaemon: true)
            throw error
        }
        return launch
    }

    /// Ends this launch: its settings watcher, windows and connection, and when `endingDaemon` the daemon with its
    /// terminals (else the next launch reconnects to it, as an update's relaunch does).
    private static func quit(_ launch: Launch, endingDaemon: Bool) async {
        launch.settings.stop()
        let services = launch.services
        services.closeWindowsForTest()
        guard let connection = services.daemon.connection else { return }
        services.daemon.shutdownConnection()
        await connection.close()
        if endingDaemon { _ = try? await connection.shutdownDaemon(endTerminals: true) }
    }

    private static func capture(_ body: () async throws -> Void) async -> Result<Void, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    private static func withDaemon(_ body: (DaemonLauncher, URL) async throws -> Void) async throws {
        let binary = try #require(SameTreeDaemonBinary.url)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cn-urj-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("cmux.json")
        try Data("{}\n".utf8).write(to: config)
        let launcher = DaemonLauncher(
            configuration: .init(binary: binary, session: "cn-urj-\(UUID().uuidString.prefix(8).lowercased())",
                                 stateDirectory: root.appendingPathComponent("state")),
            environment: { ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "TERM": "xterm-256color",
                            "CMUX_NEXT_CONFIG_FILE": config.path] })
        try await body(launcher, config)
    }

    private static func until(_ condition: () async throws -> Bool, within timeout: Duration = .seconds(20),
                              report: () async -> String = { "" }, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + timeout
        // test-poll: the condition spans AppKit windows and a daemon round trip with no single signal
        while !(try await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let met = try await condition()
        let detail = met ? "" : await report()
        try #require(met, "timed out: \(detail)", sourceLocation: sourceLocation)
    }
}
