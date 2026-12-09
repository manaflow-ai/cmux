import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextLayout
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Behavioral regression tests for parked chrome-token pausing across `TabStripView`,
/// `PaneContentView`, `PaneController`, and `WorkspaceContentController`.
@MainActor @Suite(.serialized, .closesItsWindows) struct ParkedChromePauseBehaviorTests {
    @Test func tabStripPausedBeforeWindowEntrySyncsCellLooksOnUnpark() {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        let savedStyle = design.chromeStyle
        let savedSide = design.sidebarSide
        defer {
            design.chromeStyle = savedStyle
            design.sidebarSide = savedSide
        }

        // Construct strip while at initial style/side, then mutate before pausing to simulate
        // stale `cellLooks` that existed before `setTokenObservationPaused(true)` snapshotted epoch.
        let model = TabStripModel(tabs: [TabItem(id: TabID("t1"), title: "One")])
        let strip = TabStripView(model: model)
        let targetStyle: ChromeStyle = savedStyle == .flat ? .shell : .flat
        let targetSide: SidebarSide = savedSide == .left ? .right : .left
        design.chromeStyle = targetStyle
        design.sidebarSide = targetSide

        // Pause BEFORE entering a window (epoch snapshot already includes targetStyle/targetSide).
        strip.setTokenObservationPaused(true)
        #expect(strip.tokenGate.isPaused)
        #expect(strip.cellLooks.chromeStyle == savedStyle, "cellLooks has not yet synced")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = strip

        // Entering window while paused skips observation start and marks needsTokenSyncOnResume.
        #expect(strip.needsTokenSyncOnResume)
        #expect(strip.cellLooks.chromeStyle == savedStyle, "no cellLooks work runs while parked")

        // Unparking forces a non-animated token snapshot sync even though epoch did not move during pause.
        strip.setTokenObservationPaused(false)
        #expect(!strip.tokenGate.isPaused)
        #expect(!strip.needsTokenSyncOnResume)
        #expect(strip.cellLooks.chromeStyle == targetStyle)
        #expect(strip.cellLooks.sidebarSide == targetSide)
    }

    @Test func paneContentViewDuplicatePausePreservesHidesLoneTabAndResyncs() {
        let design = DesignSettings.shared
        let savedHideLone = design.hideLoneChatTab
        defer { design.hideLoneChatTab = savedHideLone }
        design.hideLoneChatTab = true

        let stripModel = TabStripModel(tabs: [TabItem(id: TabID("chat"), title: "Chat")])
        let pane = PaneContentView(stripModel: stripModel, reveal: LaunchReveal(deadline: .zero))
        #expect(stripModel.hidesLoneTab == true)

        pane.setChromeTokensPaused(true)
        #expect(pane.chromeGate.isPaused)

        // Flip hidesLoneTab via tab count (without touching DesignSettings.chromeTokenEpoch).
        stripModel.tabs.append(TabItem(id: TabID("t2"), title: "Two"))
        #expect(stripModel.hidesLoneTab == false)

        // Duplicate pause must be a no-op and MUST NOT overwrite `pausedHidesLoneTab`.
        pane.setChromeTokensPaused(true)
        pane.needsLayout = false

        // Unpausing must detect the hidesLoneTab change and request layout.
        pane.setChromeTokensPaused(false)
        #expect(!pane.chromeGate.isPaused)
        #expect(pane.needsLayout == true)
    }

    @Test func parkedWorkspaceNewPaneControllerStartsWithChromeTokensPaused() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"parked-pane-pause-test","generation":"g1"}"#
        store.connectionState = .connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8)))
        let p1 = PaneSnapshot(id: CmuxNextDaemon.PaneID(rawValue: 1), tabs: [TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: 1), title: "~")])
        let p2 = PaneSnapshot(id: CmuxNextDaemon.PaneID(rawValue: 2), tabs: [TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: 2), title: "Two")])
        let col1 = ColumnSnapshot(id: CmuxNextDaemon.ColumnID(rawValue: 11), width: 0.5, layout: .leaf(p1.id))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(p1.id), columns: [col1], panes: [p1, p2])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])]))

        let workspace = try #require(store.workspaces.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let content = WorkspaceContentController(workspace: workspace, daemon: services.daemon, services: services, state: state)
        defer { withExtendedLifetime((services, state)) { content.teardown() } }

        // Park workspace -> existing panes pause chrome tokens.
        content.park(serial: 1)
        #expect(content.drawsNothing)
        let firstPane = try #require(content.panes.values.first)
        #expect(firstPane.isSuspended)
        #expect(firstPane.view.chromeGate.isPaused)
        #expect(firstPane.view.stripView.tokenGate.isPaused)

        // A new PaneController created while its workspace is already parked starts paused too.
        let secondModel = try #require(workspace.screens.first?.panes.first { $0.handle == p2.id })
        let secondPane = PaneController(pane: secondModel, daemon: services.daemon, layoutPaneID: LayoutPaneID(secondModel.id),
                                        services: services, state: state, workspace: content)
        defer { secondPane.teardown() }
        #expect(secondPane.isSuspended)
        #expect(secondPane.view.chromeGate.isPaused)
        #expect(secondPane.view.stripView.tokenGate.isPaused)

        // Unparking resumes existing pane chrome tokens.
        content.unpark()
        #expect(!content.drawsNothing)
        #expect(!firstPane.isSuspended)
        #expect(!firstPane.view.chromeGate.isPaused)
        #expect(!firstPane.view.stripView.tokenGate.isPaused)
    }
}
