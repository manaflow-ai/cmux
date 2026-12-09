import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFocus
import CmuxNextFocusUI
import Foundation
import Testing

/// Cmd-T then Cmd-L, a few frames apart (2026-12-08): the address field took the keyboard and its card opened, then
/// the card closed by itself. The New Tab key opens a key hold (`NewTabInputCoordinator`) that gives the page's field
/// the keyboard when the page reports its field ready, a few frames after the key. The hold did that with a held key
/// or with none, and also after the person had put the keyboard somewhere himself: the address field resigned to the
/// page, and a field that resigns closes its card (`AddressBarView.controlTextDidEndEditing`).
///
/// The rule: after the person put the keyboard in a field himself, the hold moves it nowhere, at the page's readiness
/// or at a focus settle. With no move of his, the page's field takes the keyboard at its readiness, as before.
///
/// The scene has the product's own omnibar row over the page, so the address field, its edit and its card are the
/// product's. The row is attached by the call the pane makes when it shows an agent page's tab
/// (`AgentPaneView.attachOmnibarRow`): the tab of this rig is a plain tab of a fixed tree, for which the pane attaches none.
@MainActor @Suite(.serialized)
struct NewTabHoldLeftByThePersonTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private struct Scene {
        let services: AppServices
        let controller: WindowController
        let window: NSWindow
        /// The pane of the opening: it shows the New Tab page.
        let pane: PaneController
        let page: AgentPaneView
        /// The omnibar row over the page, and its address bar.
        let row: NewTabOmnibarRow
        var bar: AddressBarView { row.chrome.addressBar }
        /// The hold's token: the page acknowledges its field with it.
        let token: String
        var router: KeyRouter { services.keyRouter }
        var input: NewTabInputCoordinator { services.keyRouter.newTabInputCoordinator }

        /// The page reports its field ready, then the window's focus settles: the 2 moments at which a hold drains.
        func pageIsReadyAndFocusSettles() {
            input.acknowledge(token, in: window)
            router.focusDidSettle(controller.focus.state, in: window)
        }

        /// The address field has the keyboard: the window's first responder is its editor.
        var fieldHasKeyboard: Bool { (window.firstResponder as? NSView)?.isDescendant(of: bar) == true && bar.debugSnapshot.fieldEditorActive }
        /// What has the keyboard, for a failure's text.
        var has: String { String(describing: window.firstResponder) }
    }

    /// One workspace, two panes side by side. The first has one tab; the second has 2 and shows its first (its second
    /// is for the page of the opening: `NewTabHoldByHandOpening`).
    private static func tree() -> DaemonTree {
        let first = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let second = PaneSnapshot(id: PaneID(rawValue: 2), tabs: [UInt64(2), 102].map { TabSnapshot(surface: SurfaceID(rawValue: $0), title: "~") })
        let layout: LayoutNode = .split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(first.id), b: .leaf(second.id))
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: layout, panes: [first, second])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "left-hold-ws"), name: "left hold", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "left-hold-ws"), index: 0)])
        return tree
    }

    private static func key(_ character: String, keyCode: UInt16, command: Bool = false, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? [.command] : [],
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                      characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
    }

    /// A window whose second pane shows a New Tab page with a bar over it, opened by a New Tab key whose hold still
    /// waits for the page's field (the opening by hand of `NewTabHoldFocusTests`). The focus model names the first
    /// pane, as when the key came from the other pane's +.
    private static func withAnOpenHold(_ body: (Scene) async throws -> Void) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["left-hold-ws"], frame: CGRect(x: 200, y: 200, width: 1200, height: 760)))
        let directory = FileManager.default.temporaryDirectory.appending(path: "new-tab-left-hold-\(UUID().uuidString)")
        var pageKey: String?
        defer {
            if let pageKey {
                services.agentTabs.views[pageKey] = nil
                services.agentTabs.newTabPages[pageKey] = nil
            }
            controller.teardown()
            controller.window?.close()
            try? FileManager.default.removeItem(at: directory)
        }
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(controller.workspaceContent)
        try #require(content.panes.count == 2, "the window never showed the workspace's two panes")
        content.contentView.layoutSubtreeIfNeeded()
        let window = try #require(controller.window)
        let models = try #require(store.workspaces.first?.screens.first?.panes)
        try #require(models.count == 2)
        let focused = try #require(content.paneController(key: models[0].id))
        let other = try #require(content.paneController(key: models[1].id))
        for _ in 0..<100 where other.currentTabKey == nil { try await Task.sleep(for: .milliseconds(10)) }
        if other.currentTabKey == nil { other.showSelected() }
        let key = try NewTabHoldByHandOpening.pagesTab(of: other)
        pageKey = key

        // The second pane's second tab is a New Tab page whose field has not reported ready yet.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "index.html")
        try Data("<html><body><input></body></html>".utf8).write(to: file)
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.becomeNewTab(AgentPaneNewTab(kind: .agent))
        let page = try #require(AgentPaneView(model: model, source: .bundled(file)))
        page.frame = other.view.bounds
        other.view.addSubview(page)
        services.agentTabs.views[key] = page
        services.agentTabs.newTabPages[key] = (AgentPaneNewTab(kind: .agent),
                                               NewTabPageHandler(open: { _, _ in }, jump: { _, _ in }, editShortcut: { _ in }))
        try #require(page.window === window && !page.isHiddenOrHasHiddenAncestor, "the page is not shown in the window")

        controller.focus.send(.focusPane(focused.paneKey, source: .programmatic))
        try #require(controller.focus.state.pane == focused.paneKey, "the first pane does not have focus")

        // The opening's hold, as NewTabPage.open begins it: only the field's readiness, or the person, may end it here.
        let input = services.keyRouter.newTabInputCoordinator
        input.holdLimit = .seconds(600)
        input.scheduleDeadline = { _, _ in Task {} }
        let token = try #require(input.begin(for: other))
        try await NewTabHoldByHandOpening.showsItsPage(in: key, of: other, hold: input, controller: controller, focused: focused, keyboard: nil)
        // The page's omnibar row, as the pane's show of an agent page attaches it. Focus Location in a pane with its own
        // field in the tab row (the compact layout) goes to that field, so the rig needs the layout with the row.
        try #require(OmnibarPlacement.current == .separate, "setup: the address bar's layout is not the separate row")
        page.attachOmnibarRow(key: key, machine: nil, services: services)
        let row = try #require(page.topBar.view as? NewTabOmnibarRow, "setup: the page has no omnibar row after the attach")
        page.needsLayout = true
        page.layoutSubtreeIfNeeded()
        try #require(page.showsToolbarRow && !row.isHiddenOrHasHiddenAncestor && row.window === window, "setup: the omnibar row over the page does not show")
        try #require(input.isHolding(in: window), "setup: no hold waits for the page's field: \(input.log)")
        try await body(Scene(services: services, controller: controller, window: window, pane: other, page: page, row: row, token: token))
    }

    /// The report. Cmd-T; then Cmd-L before the page's field is ready; then the readiness and a focus settle.
    @Test func cmdLAfterTheNewTabKeyKeepsTheKeyboardInTheAddressField() async throws {
        try await Self.withAnOpenHold { scene in
            scene.pane.focusLocation(ActionInvocation(origin: .user))
            try #require(scene.fieldHasKeyboard, "setup: Cmd-L did not give the address field the keyboard (first responder \(scene.has))")
            let before = scene.bar.debugSnapshot
            try #require(scene.bar.isEditing && before.phase != "idle", "setup: the omnibar's card is not open after Cmd-L (phase \(before.phase))")

            scene.pageIsReadyAndFocusSettles()

            let after = scene.bar.debugSnapshot
            #expect(scene.fieldHasKeyboard, "the address field lost the keyboard to \(scene.has) when the page was ready: \(scene.input.log)")
            #expect(scene.bar.isEditing && after.phase == before.phase, "the omnibar's card closed when the page was ready (phase \(before.phase) to \(after.phase)): \(scene.input.log)")
            #expect(after.fieldText == before.fieldText, "the address field's text changed from \(before.fieldText) to \(after.fieldText)")
            #expect(after.fieldSelection == before.fieldSelection, "the address field's selection changed from \(String(describing: before.fieldSelection)) to \(String(describing: after.fieldSelection))")
            #expect(!scene.input.isHolding(in: scene.window), "a hold still waits after the person moved the keyboard: \(scene.input.log)")
            #expect(!scene.input.log.contains { $0.hasPrefix("drained to field") }, "the hold drained to the page's field: \(scene.input.log)")
            #expect(scene.input.log.contains { $0.hasPrefix("release: the person moved the keyboard") }, "the hold did not end as left by the person: \(scene.input.log)")
        }
    }

    /// A click of the person into the address field. AppKit makes the field the first responder while the click is
    /// dispatched, and the window's responder gate tells the hold (`ResponderMoveGate.moved(to:)`). No click is
    /// dispatched here, so the gate of a click is made by hand around the move.
    @Test func aClickIntoTheAddressFieldAfterTheNewTabKeyKeepsTheKeyboardThere() async throws {
        try await Self.withAnOpenHold { scene in
            let click = ResponderMoveGate(window: scene.window, log: nil, inInputEvent: true, focusModelApplies: false)
            scene.bar.focus()
            try #require(scene.fieldHasKeyboard, "setup: the address field did not take the keyboard (first responder \(scene.has))")
            click.moved(to: scene.window.firstResponder)
            let before = scene.bar.debugSnapshot

            scene.pageIsReadyAndFocusSettles()

            let after = scene.bar.debugSnapshot
            #expect(scene.fieldHasKeyboard, "the field the person clicked lost the keyboard to \(scene.has) when the page was ready: \(scene.input.log)")
            #expect(scene.bar.isEditing && after.phase == before.phase, "the omnibar's card closed when the page was ready (phase \(before.phase) to \(after.phase)): \(scene.input.log)")
            #expect(!scene.input.isHolding(in: scene.window), "a hold still waits after the person moved the keyboard: \(scene.input.log)")
            #expect(!scene.input.log.contains { $0.hasPrefix("drained to field") }, "the hold drained to the page's field: \(scene.input.log)")
        }
    }

    /// A move that is not the person's leaves the hold as it was: a move outside a key or click, the focus model's own
    /// move, a move that the system routed, and a key or click that gave the keyboard to a view that is no text input.
    @Test func aMoveThatIsNotThePersonsLeavesTheHold() async throws {
        try await Self.withAnOpenHold { scene in
            let window = scene.window
            scene.bar.focus()
            try #require(scene.fieldHasKeyboard, "setup: the address field did not take the keyboard (first responder \(scene.has))")
            ResponderMoveGate(window: window, log: nil, inInputEvent: false, focusModelApplies: false).moved(to: window.firstResponder)
            ResponderMoveGate(window: window, log: nil, inInputEvent: true, focusModelApplies: true).moved(to: window.firstResponder)
            ResponderMoveGate(window: window, log: nil, inInputEvent: true, focusModelApplies: false,
                              route: FocusRoute(.system, "a test's system move")).moved(to: window.firstResponder)
            ResponderMoveGate(window: window, log: nil, inInputEvent: true, focusModelApplies: false).moved(to: scene.page.webView)
            try #require(window.makeFirstResponder(nil) && !scene.fieldHasKeyboard, "setup: the address field kept the keyboard")

            scene.input.acknowledge(scene.token, in: window)

            #expect(window.firstResponder === scene.page.webView, "the page's field did not take the keyboard at its readiness (first responder \(scene.has)): \(scene.input.log)")
            #expect(scene.input.log.contains { $0.hasPrefix("drained to field") }, "the hold did not drain to the page's field: \(scene.input.log)")
        }
    }

    /// The companion. With no move of the person and no key held, the page's field takes the keyboard at its
    /// readiness, as before.
    @Test func withNoMoveOfThePersonThePagesFieldTakesTheKeyboard() async throws {
        try await Self.withAnOpenHold { scene in
            scene.input.acknowledge(scene.token, in: scene.window)

            #expect(scene.window.firstResponder === scene.page.webView, "the page's field did not take the keyboard at its readiness (first responder \(scene.has)): \(scene.input.log)")
            #expect(!scene.input.isHolding(in: scene.window), "the hold did not end at the page's readiness: \(scene.input.log)")
            #expect(scene.input.log.contains { $0.hasPrefix("drained to field") }, "the hold did not drain to the page's field: \(scene.input.log)")
            #expect(scene.controller.focus.state.pane == scene.pane.paneKey, "the focus model does not name the page's pane")
        }
    }

    /// Keys typed after the New Tab key, then Cmd-L, all before the page's field is ready. The keys go on before
    /// Cmd-L runs (a chord never runs before keys typed ahead of it), so none of them is typed into the address
    /// field, and the hold is over when Cmd-L moves the keyboard. Where those keys land is the key router's rule for
    /// keys typed ahead of a chord, not the hold's: this test does not read the page's text.
    @Test func keysTypedBeforeCmdLGoOnBeforeItAndNotIntoTheAddressField() async throws {
        try await Self.withAnOpenHold { scene in
            let window = scene.window
            for event in [try Self.key("h", keyCode: 4, in: window), try Self.key("i", keyCode: 34, in: window)] {
                #expect(scene.router.interceptKeyDown(event, in: window), "the hold did not take \(event.characters ?? "")")
            }
            #expect(!scene.input.capture(try Self.key("l", keyCode: 37, command: true, in: window), in: window), "the hold took Cmd-L")
            #expect(!scene.input.isHolding(in: window), "the hold kept its keys behind Cmd-L: \(scene.input.log)")
            #expect(scene.input.log.contains { $0.hasPrefix("release: chord, keys to") }, "the typed keys did not go on before Cmd-L: \(scene.input.log)")
            scene.pane.focusLocation(ActionInvocation(origin: .user))
            try #require(scene.fieldHasKeyboard, "setup: Cmd-L did not give the address field the keyboard (first responder \(scene.has))")
            let before = scene.bar.debugSnapshot

            scene.pageIsReadyAndFocusSettles()

            #expect(scene.fieldHasKeyboard, "the address field lost the keyboard to \(scene.has) when the page was ready: \(scene.input.log)")
            #expect(scene.bar.isEditing, "the omnibar's card closed when the page was ready: \(scene.input.log)")
            #expect(before.fieldText.isEmpty && scene.bar.debugSnapshot.fieldText.isEmpty, "keys typed before Cmd-L went into the address field: \(scene.bar.debugSnapshot.fieldText)")
        }
    }
}
