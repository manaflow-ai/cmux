import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// A held New Workspace key went on with nothing in the content area from about its tenth workspace to its last (a
/// run of 2026-12-09, new workspaces placed after the current one). While the key is held the window keeps one
/// workspace on screen, the first one of the hold, and hands that hold on at each key (`PanePaintHold.handOff`) until
/// one workspace's page drew. The window's own content is already the newest workspace then, and the kept one is
/// parked. Its pane was parked before the daemon answered its creation, so the pane still presents its tab under the
/// tab's stand-in key; the store moved the page view to the daemon's tab id at the answer, and dropped the name that
/// tied the two once the daemon's tree no longer listed the stand-in (`AgentTabStore.releaseGoneTabs`). From then no
/// key of that page view said that a pane draws it, so the next New Workspace key took it as an idle one
/// (`AgentTabStore.idlePage`), out of the workspace that was on screen, and each later key handed on a hold that
/// kept an empty pane.
///
/// The row builds that state by the app's own calls and then holds the key:
///
/// 1. One New Workspace key (it takes the workspace that the window made ahead), the window's swap to it (the call
///    that the key queued, `WorkspaceSpawner.shown`), and the window's swap back to the start workspace, in ONE turn
///    of the main thread: the daemon has not answered the key's creation when its workspace is parked, as under a
///    held key on a loaded Mac. The start workspace has a page that has not painted, so the window keeps the key's
///    workspace on screen (the hold of a held key from its second key on), and the hold's limit never passes.
/// 2. The row waits until the store has the page view under the daemon's tab id and no name ties the stand-in key
///    to it, and checks that the store's own question by key says that no pane draws it.
/// 3. A hold of New Workspace keys, a frame of the app after each. Before each key the row reads which New Tab page
///    views lie in the view that the window's hold keeps on screen. Want, at each key: when the key's call returns,
///    each of them is still the page view of the tab that had it; and after the key's frames, while the hold still
///    keeps that view, each of them still lies in it.
///
/// Both placements of a new workspace run: nothing on this path reads the placement.
///
/// Limits. Each page view is a WebKit one (the package's tests have no Chromium host), and the pool of pages made
/// ahead is empty. The row reads which tab has a page view and which view it lies in, not what the window draws. A
/// key pressed after the hold ended (the next workspace's page drew) has no kept workspace and is not counted; the
/// row prints how many keys were.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewWorkspaceKeptPageTests {
    typealias Moves = NewTabHoldMovesItsPageTests

    /// The keys of the row's hold.
    static let held = 6

    /// The tab key that the store has page view `view` under now.
    static func key(of view: AgentPaneView, _ services: AppServices) -> String? {
        services.agentTabs.views.entries.first { $0.value === view }?.key.key
    }

    /// The New Tab page views that lie in `kept` now, each with the tab key that the store has it under.
    static func pages(in kept: NSView, _ services: AppServices) -> [(view: AgentPaneView, key: String)] {
        services.agentTabs.views.entries.compactMap { entry in
            entry.value.model.newTab != nil && entry.value.isDescendant(of: kept) ? (view: entry.value, key: entry.key.key) : nil
        }
    }

    /// Gives the app `workspaces.newPlacement` `placement`, from a settings file of the row's own in `folder`.
    static func place(_ placement: NewWorkspacePlacement, in folder: URL, _ services: AppServices) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("cmux.json")
        try Data(#"{"workspaces":{"newPlacement":"\#(placement.rawValue)"}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        try #require(services.settings?.snapshot.newWorkspacePlacement == placement, "setup: the app did not take the placement")
    }

    @Test(arguments: [NewWorkspacePlacement.top, .afterCurrent])
    func aHeldNewWorkspaceKeyTakesNoPageViewOfTheWorkspaceThatTheWindowKeepsOnScreen(placement: NewWorkspacePlacement) async throws {
        let row = "cn-kept-page-\(placement.rawValue.lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(row)-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await NewTabPageAtItsFrameTests.withAnEmptyPool(row, usedPages: false) { services, _, pane, _ in
            let tabs = services.agentTabs, store = services.daemon.store
            let controller = try #require(services.windows.active, "setup: no window")
            try await Self.place(placement, in: folder, services)
            let start = try #require(controller.content, "setup: the window shows no workspace")
            let first = try #require(pane.currentTabKey, "setup: the pane shows no tab")
            try #require(tabs.isNewTabPage(first), "setup: the app's first tab is no New Tab page")
            try await Moves.makesItsWorkspaceAhead(controller, services, row: row)
            let ahead = try #require(store.reservedWorkspace?.tabKey, "setup: the store has no made-ahead workspace")
            let page = try #require(tabs.existingView(ahead), "setup: the tab of the made-ahead workspace has no page view")
            try await PasswordManagerRouteTests.until({ controller.reservedContent.ready.map { page.isDescendant(of: $0.contentView) } == true },
                                                      within: .seconds(10), report: { "setup: the page view of the made-ahead workspace is not in that workspace's view" })
            // The app's own first page counts as one that the person used: no key of the row can take it.
            tabs.existingView(first)?.model.hostTouch.mark("the test's setup")
            try #require(page.isUntouchedNewTab, "setup: the page view of the made-ahead workspace is no untouched New Tab page")
            // No workspace is made ahead from here on: the first key takes the one that is there, each later key makes its own.
            store.reservationPaused = true
            defer { store.reservationPaused = false }
            // The limit of the window's hold never passes on its own.
            controller.root.paintHold.clock = ManualClock()

            // Step 1, one turn of the main thread (no wait in it, so the daemon's answer is not read in it).
            try #require(services.registry.perform("newTab", invocation: ActionInvocation(origin: .user)), "setup: the first New Workspace key was refused")
            try #require(controller.state.workspaceID != start.workspace.id, "setup: the first New Workspace key did not select its workspace in its turn")
            controller.showWorkspace(requested: controller.state.workspaceID)
            let heldForItsFrame = controller.root.paintHold.kept != nil
            controller.root.paintHold.end() // a hold for the key's workspace's own first frame ends here, as at its limit
            let kept = try #require(controller.content, "setup: the window shows no workspace after the first key")
            try #require(kept !== start && page.isDescendant(of: kept.contentView) && tabs.existingView(ahead) === page,
                         "setup: the window does not show the made-ahead workspace with its page view after the first key")
            let presented = kept.panes.values.compactMap(\.currentTabKey)
            let waiting = WorkspaceSwitchNoBlankFrameTests.UnpaintedPage(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            waiting.hasPicture = false
            start.contentView.addSubview(waiting)
            controller.state.showWorkspace(start.workspace.id)
            controller.showWorkspace(requested: controller.state.workspaceID)
            try #require(controller.content === start, "setup: the window did not go back to the start workspace")
            try #require(controller.root.paintHold.kept === kept.contentView, "setup: the window does not keep the key's workspace on screen")

            // Step 2: the daemon answers the key's creation while its workspace is parked and on screen.
            try await PasswordManagerRouteTests.until({
                Self.key(of: page, services).map { !ProvisionalTab.isProvisional($0) && tabs.resolve(ahead) == ahead } == true
            }, within: .seconds(20), report: {
                "setup: the store did not move the page view to the daemon's tab id and drop the stand-in's name: the page view's key is now \(Self.key(of: page, services) ?? "none"), the stand-in key names \(tabs.resolve(ahead))"
            })
            let real = try #require(Self.key(of: page, services), "setup: no tab has the page view")
            try #require(controller.content === start && controller.root.paintHold.kept === kept.contentView,
                         "setup: the window stopped keeping the key's workspace on screen while the daemon answered")
            try #require(page.isDescendant(of: kept.contentView) && page.isUntouchedNewTab && !page.model.neverPooled && store.reservedWorkspace == nil,
                         "setup: the kept workspace's page view left it, was touched or is kept out of the idle pages, or the store has a made-ahead workspace")
            let drawnByKey = tabs.idlePanes.draws(real, nil)
            try #require(!drawnByKey, "setup: the store's question by key says that a pane draws the kept workspace's page view; the row needs the state in which it does not")

            // Step 3: the hold.
            var counted = 0, bare: [Int] = [], lines: [String] = []
            for number in 1...Self.held {
                let onScreen = controller.root.paintHold.kept
                let inside = onScreen.map { Self.pages(in: $0, services) } ?? []
                let before = Set(store.workspaces.map(\.id))
                try #require(services.registry.perform("newTab", invocation: ActionInvocation(origin: .user)), "setup: New Workspace key \(number) was refused")
                // In the key's own turn: each of those page views is still the page view of the tab that had it.
                let taken = inside.filter { Self.key(of: $0.view, services) != $0.key }.count
                await NewTabPageAtItsFrameTests.frame(services)
                let made = try #require(store.workspaces.first { !before.contains($0.id) }?.id, "setup: New Workspace key \(number) made no workspace in its turn")
                try await PasswordManagerRouteTests.until({ controller.content?.workspace.id == made && controller.content?.focusedPane != nil },
                                                          within: .seconds(5), report: { "setup: the window shows no focused pane of the workspace of key \(number)" })
                await NewTabPageAtItsFrameTests.frame(services)
                // After the key's frames: while the window still keeps that view on screen, each of those page views lies in it.
                var left = 0, still = false
                if let onScreen, controller.root.paintHold.kept === onScreen {
                    still = true
                    left = inside.filter { !$0.view.isDescendant(of: onScreen) }.count
                }
                if !inside.isEmpty { counted += 1 }
                if taken + left > 0 { bare.append(number) }
                lines.append("key \(number): page views in the kept view before it \(inside.count), taken in the key's turn \(taken), kept after its frames \(still), out of the kept view then \(left)")
            }
            print("""
                KEPT WORKSPACE PAGE: \(row), a hold of \(Self.held) New Workspace keys with the first key's workspace kept on screen by \
                the window; the window held the start workspace for that workspace's own first frame: \(heldForItsFrame); the keys that \
                its panes presented when it was parked: \(presented), the made-ahead key \(ahead), the key of its page view at the hold \
                \(real); the store's question by key said that a pane draws that page view: \(drawnByKey); keys pressed while the \
                window kept a view with a New Tab page view on screen: \(counted); keys that left the kept workspace without its page \
                view: \(bare.count) \(bare); each key: \(lines)
                """)
            #expect(counted >= 1, "no key of the hold was pressed while the window kept a workspace with a New Tab page view on screen")
            #expect(bare.isEmpty,
                    "\(bare.count) of \(counted) New Workspace keys pressed while the window kept a workspace on screen left that workspace without its page view (keys \(bare)), want 0: \(lines)")
            try await PasswordManagerRouteTests.until({ !store.workspaces.contains(where: \.isProvisional) },
                                                      report: { "the daemon did not answer each New Workspace key of the row" })
        }
    }
}
