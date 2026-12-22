import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemonService
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// `cmux pane open-files-as --path DIR` and `cmux pane open-find-as --path DIR`:
/// the CLI (and MCP) run of Open Files / Find as Pane opens on the folder the
/// script names, not the focused terminal's. Open Files as Pane is a right split,
/// while Open Files remains a tab in the source pane.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct OpenAsPaneFolderTests {
    @Test func openFilesAsPaneOpensNamedFolderInRightSplit() async throws {
        try await Self.run("palette.openFilesPane", origin: .user, path: true) { services, key, store in
            _ = try #require(services.viewers.filesPanes.route(for: key))
            let intent = try #require(store.pendingIntents.first)
            guard case .splitPane(let target, let direction, _, let provisional) = intent else {
                Issue.record("Open Files as Pane did not create a split intent: \(intent)")
                return
            }
            #expect(target == PaneID(rawValue: 1))
            #expect(direction == .right)
            #expect(provisional.tab?.conversation?.page == InternalPageID.filesPane.rawValue)
            #expect(provisional.tab?.conversation?.route == services.viewers.filesPanes.route(for: key))
        }
    }

    @Test func cliOpenFilesAsPaneUsesTheSameRightSplitDestination() async throws {
        try await Self.run("palette.openFilesPane", origin: .cli, path: true) { services, key, store in
            _ = try #require(services.viewers.filesPanes.route(for: key))
            let intent = try #require(store.pendingIntents.first)
            guard case .splitPane(_, let direction, _, _) = intent else {
                Issue.record("CLI Open Files as Pane did not create a split intent: \(intent)")
                return
            }
            #expect(direction == .right)
        }
    }

    @Test func openFilesStillOpensATabInTheSourcePane() async throws {
        try await Self.run("files.open", origin: .user, path: false) { services, key, store in
            _ = try #require(services.viewers.filesPanes.route(for: key))
            let intent = try #require(store.pendingIntents.first)
            guard case .createTab(let target, let provisional, _) = intent else {
                Issue.record("Open Files changed its destination: \(intent)")
                return
            }
            #expect(target == PaneID(rawValue: 1))
            #expect(provisional.conversation?.page == InternalPageID.filesPane.rawValue)
        }
    }

    @Test func openFilesAsPaneRefusesWithoutASplitCapableDaemon() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-open-as-pane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (services, controller) = try Self.services(capabilities: [.pageTabs])
        defer { controller.teardown(); controller.window?.close() }
        let invocation = ActionInvocation(arguments: ["path": .string(folder.path)], origin: .cli)
        let refusal = services.registry.capturingRefusal {
            #expect(services.registry.perform("palette.openFilesPane", invocation: invocation))
        }
        #expect(refusal == RefusalStrings.needsDaemonCapability(DaemonCapability.conversationTabSplit.rawValue))
    }

    @Test func openFilesAsPaneRefusesWithoutAWindow() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-open-as-pane-\(UUID().uuidString)", isDirectory: true)
        let invocation = ActionInvocation(arguments: ["path": .string(folder.path)], origin: .cli)
        let refusal = services.registry.capturingRefusal {
            #expect(services.registry.perform("palette.openFilesPane", invocation: invocation))
        }
        #expect(refusal == RefusalStrings.noWindowOpen)
    }

    @Test func openFilesAsPaneReportsARejectedSplit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-open-as-pane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (services, controller) = try Self.services(capabilities: [.pageTabs, .conversationTabSplit, .splitClientKeys])
        defer { controller.teardown(); controller.window?.close() }
        for await _ in ObservationStream({ services.paneMounts.generation }) where controller.workspaceContent?.panes.isEmpty == false { break }
        services.pages.createStoreTab = { _, _, _, _, _, _ in throw DaemonError.notConnected }
        let invocation = ActionInvocation(arguments: ["path": .string(folder.path)], origin: .cli)
        let work = services.registry.capturingWork {
            #expect(services.registry.perform("palette.openFilesPane", invocation: invocation))
        }
        let task = try #require(work.first)
        let result = await task.value
        let failure = try #require(result)
        #expect(failure.cause == .connection)
        #expect(services.machines.local.store.pendingIntents.isEmpty)
        #expect(services.pages.keys(of: .filesPane).isEmpty)
    }

    @Test func openFindAsPaneSearchesTheNamedFolder() async throws {
        try await Self.run("palette.openFindPane", origin: .cli, path: true, capabilities: []) { services, key, _ in
            _ = try #require(services.fileExplorers.findPanes.route(for: key))
        }
    }

    /// One workspace with one pane holding one tab.
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "open-as-ws"), name: "open-as", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "open-as-ws"), index: 0)])
        return tree
    }

    private static func run(_ id: ActionID, origin: ActionOrigin, path: Bool,
                            capabilities: [DaemonCapability] = [.pageTabs, .conversationTabSplit, .splitClientKeys, .pageTabRoute],
                            inspect: (AppServices, String, DaemonStore) throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-open-as-pane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (services, controller) = try Self.services(capabilities: capabilities)
        let store = services.machines.local.store
        let release = AsyncStream<Void>.makeStream()
        if !capabilities.isEmpty {
            services.pages.createStoreTab = { _, _, _, _, _, _ in
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
                throw CancellationError()
            }
        }
        defer {
            controller.teardown()
            controller.window?.close()
        }
        for await _ in ObservationStream({ services.paneMounts.generation }) where controller.workspaceContent?.panes.isEmpty == false { break }
        try #require(controller.workspaceContent?.panes.isEmpty == false, "the window never showed the workspace's pane")
        if id == "palette.openFilesPane", origin == .user {
            #expect(TopPages.show(.page(.history), services: services) != nil)
            #expect(controller.shownTopPage == .page(.history))
        }
        var invocation = ActionInvocation(origin: origin)
        if path { invocation.arguments["path"] = .string(folder.path) }
        let refusal = services.registry.capturingRefusal {
            #expect(services.registry.perform(id, invocation: invocation))
        }
        #expect(refusal == nil)
        #expect(controller.shownTopPage == nil)
        let page: InternalPageID = id == "palette.openFindPane" ? .findPane : .filesPane
        let key = try #require(services.pages.keys(of: page).first)
        let route = page == .findPane ? services.fileExplorers.findPanes.route(for: key) : services.viewers.filesPanes.route(for: key)
        let expected = path ? folder.standardizedFileURL.path : FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        #expect(route == expected)
        try inspect(services, key, store)
        release.continuation.yield(())
        release.continuation.finish()
    }

    private static func services(capabilities: [DaemonCapability]) throws -> (AppServices, WindowController) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(Self.identity(capabilities).utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["open-as-ws"], frame: CGRect(x: 200, y: 200, width: 900, height: 600)))
        controller.state.savedFocusedPane = PaneID(rawValue: 1).rawValue.description
        return (services, controller)
    }

    private static func identity(_ capabilities: [DaemonCapability]) -> String {
        let list = capabilities.map { "\($0.rawValue)" }.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["# + list + "]}"
    }
}
