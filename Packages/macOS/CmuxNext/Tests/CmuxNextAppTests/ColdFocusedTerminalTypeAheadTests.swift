import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextDesign
import Foundation
import Testing

/// REOPEN-F4 (STATUS 4618; Lawrence, cmux-ad 02:35Z): a window that shows a workspace cold (a relaunch
/// restores it, a hibernated workspace comes back) gives the keyboard to its focused terminal, and a key
/// typed before that terminal's surface is shown waits for it and reaches it, in order, never dropped
/// and never another terminal's. On the feat tip the first key after a Cmd-Q keep + reopen was lost in
/// 10 of 15 cycles on a fleet host: the focus named the restored terminal, its surface came 100-200 ms later
/// (one new surface per frame, another pane's first), and the key went to no view.
///
/// The test brings a workspace back cold with the frame's surface budget already spent, so no pane's
/// surface is shown in the turn the window shows it, and types a line in that same turn. The keys go
/// through the app's key path (the key router, then the window); a held key runs again the same way
/// (the test window is never key, so `NSApp.sendEvent` would deliver it nowhere).
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ColdFocusedTerminalTypeAheadTests {
    private typealias Terminal = (pane: String, tab: String, surface: SurfaceID)

    /// A pane that spends the frame's one new surface (``ContentPresentationScheduler``). `spends`: its show makes one, so
    /// the frame's budget is spent whatever came before it.
    @MainActor private final class BudgetSpender: PresentablePane {
        var spends = false
        private var made = false
        var selectedContentIsAlive: Bool { made }
        var isFocusedInWorkspace: Bool { false }
        func showSelected() { made = spends }
        func showWhileWaiting() {}
    }

    @Test func aLineTypedAsAColdWorkspaceShowsReachesItsFocusedTerminalInOrder() async throws {
        try await Self.typeAsTheWorkspaceShowsCold(clearingFirst: false)
    }

    /// The first key is a terminal chord (Ctrl-L, which no app shortcut takes): it waits with the line and clears the
    /// screen before it runs (it was let through an empty hold and reached no view, review of #31707).
    @Test func aTerminalChordTypedFirstAsAColdWorkspaceShowsWaitsForItsTerminalToo() async throws {
        try await Self.typeAsTheWorkspaceShowsCold(clearingFirst: true)
    }

    /// The person asked for a new workspace (it replied; the window never shows it), then clicked another workspace in
    /// the sidebar, which shows cold, and types at once (review of #32148: the click ended their claim, and the hold let
    /// the keys pass on to the window while the focused terminal had no surface yet, so they reached no view).
    @Test func aLineTypedAsAColdWorkspaceShowsAfterTheClickThatLeftANewWorkspaceReachesItsTerminal() async throws {
        try await Self.typeAsTheWorkspaceShowsCold(clearingFirst: false, afterLeavingANewWorkspace: true)
    }

    /// hq#22681: at launch the restored window's pane shows its selected terminal under a selection's hold
    /// (`holdUntilShown`, PaneSelectionPresenter) before that terminal's surface exists, and the keys typed then (the
    /// launch probe's, the person's) waited with no terminal of their own: at the hold's bound they ran into a window with
    /// no surface and were lost. The surface here never comes before the bound: the keys still reach the focused terminal.
    @Test func aLineTypedUnderASelectionHoldBeforeTheSurfaceReachesTheFocusedTerminalAtTheBound() async throws {
        try await Self.typeAsTheWorkspaceShowsCold(clearingFirst: false, underASelectionHold: true)
    }

    /// `clearingFirst`: Ctrl-L before the line. `afterLeavingANewWorkspace`: a person's new workspace's hold is open, and
    /// their click ended its claim, as the cold workspace shows. `underASelectionHold`: a selection's hold is open as the
    /// line is typed, and no frame shows a surface before its bound.
    private static func typeAsTheWorkspaceShowsCold(clearingFirst: Bool, afterLeavingANewWorkspace: Bool = false, underASelectionHold: Bool = false) async throws {
        try await PinnedPageTests.withApp(heldKeyReplay: { event, window, router in
            if !router.interceptKeyDown(event, in: window) { window.sendEvent(event) }
        }) { services, connection in
            try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            window.setFrame(NSRect(x: 0, y: 0, width: 1100, height: 760), display: true)

            // A workspace with two terminals side by side, the right one focused.
            let id = try #require(await services.windows.createWorkspace(into: controller.state.id))
            @MainActor func terminals() -> [Terminal] {
                guard controller.workspaceContent?.workspace.id == id, let content = controller.workspaceContent else { return [] }
                return content.panes.values.compactMap { pane in
                    guard pane.pane.handle.rawValue < ProvisionalPane.firstHandle, let tab = pane.currentTabKey, case .terminal? = pane.currentContent,
                          let model = pane.pane.tabs.first(where: { $0.id == tab && $0.kind == .pty && !ProvisionalTab.isProvisional(surface: $0.surface) })
                    else { return nil }
                    return (pane.paneKey, tab, model.surface)
                }
            }
            @MainActor func describe() -> String {
                "workspace \(controller.workspaceContent?.workspace.id ?? "-") panes \(controller.workspaceContent?.panes.values.map { "\($0.paneKey): \($0.currentTabKey ?? "-")" } ?? [])"
                    + " focus \(controller.focus.state.resolved) first responder \(String(describing: window.firstResponder))"
            }
            try await PinnedPageTests.until({
                if controller.workspaceContent?.workspace.id != id { services.windows.show(workspaceID: id, in: controller.state) }
                return terminals().count == 1
            }, report: { "waiting for the workspace's terminal: \(describe())" })
            var terminal = ActionInvocation(origin: .user)
            terminal.opensTerminal = true
            #expect(services.registry.perform("splitRight", invocation: terminal))
            try await PinnedPageTests.until({ terminals().count == 2 }, report: { "waiting for the split's terminal: \(describe())" })
            let content = try #require(controller.workspaceContent)
            let paneX = Dictionary(uniqueKeysWithValues: terminals().map { ($0.pane, content.paneController(key: $0.pane)?.view.frame.minX ?? 0) })
            let ordered = terminals().sorted { paneX[$0.pane, default: 0] < paneX[$1.pane, default: 0] }
            let left = ordered[0], right = ordered[1]
            PaneHandlers.focus(try #require(content.paneController(key: right.pane)).layoutPaneID, in: content)
            try await PinnedPageTests.until({ controller.focus.state.resolved == .terminal(pane: right.pane, tab: right.tab)
                    && (window.firstResponder as? NSView)?.isDescendant(of: content.paneController(key: right.pane)?.view ?? NSView()) == true },
                report: { "waiting for the keyboard on the right terminal: \(describe())" })
            let coordinator = services.keyRouter.creationInputCoordinator
            try await PinnedPageTests.until({ !coordinator.isHolding(in: window) }, report: { "waiting for the split's creation hold to end" })
            // Both shells are ready before the line is typed.
            for shell in [left, right] {
                try await connection.send(shell.surface, text: "echo ready$((3*3))\r")
                let shown = try? await connection.request(WaitForTextRequest(surface: shell.surface, pattern: "ready9", timeoutMs: 20_000), timeout: .seconds(25))
                try #require(shown?.matched == true, "the shell of \(shell.tab) never answered")
            }

            // Another workspace, then this one hibernates: its panes and surfaces go, its focus stays remembered.
            let other = try #require(await services.windows.createWorkspace(into: controller.state.id))
            try await PinnedPageTests.until({
                if controller.workspaceContent?.workspace.id != other { services.windows.show(workspaceID: other, in: controller.state) }
                return controller.workspaceContent?.workspace.id == other && controller.workspaceContent?.panes.isEmpty == false
            }, report: { "waiting for the other workspace: \(describe())" })
            services.hibernateWorkspace(id)
            try await PinnedPageTests.until({ !services.cache.hasContent(for: left.tab) && !services.cache.hasContent(for: right.tab) },
                                            report: { "the hibernated workspace kept a surface: \(describe())" })

            // The test is the presentation's clock: no frame shows the cold workspace's surfaces before the hold's bound.
            let frames = PaneDropRig.Frames(), clock = services.presentation.frames
            if underASelectionHold {
                services.presentation.frames = frames
                try await Task.sleep(for: .milliseconds(200)) // a frame the app's clock had asked for runs first
                coordinator.holdLimit = .milliseconds(500)
            }

            // In one turn: the frame's surface budget is spent, the workspace shows cold, and the line is typed.
            let nonce = String(UInt32.random(in: 100_000...999_999))
            if afterLeavingANewWorkspace {
                let ticket = try #require(coordinator.beginWorkspace(in: controller), "a person's new workspace opened no key hold")
                coordinator.resolve(ticket, landed: true, workspace: "never-shown-\(nonce)", in: window)
                // The person's click on the cold workspace's sidebar row (the app's one mouse-down subscription).
                let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 40, y: 300), modifierFlags: [],
                                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                coordinator.personActed(in: window, event: click)
                #expect(coordinator.isHolding(in: window), "the test needs the new workspace's hold still open as the line is typed")
            }
            let spender = BudgetSpender()
            spender.spends = underASelectionHold
            _ = services.presentation.showNow(spender) // false: another pane spent it already
            services.windows.show(workspaceID: id, in: controller.state)
            #expect(controller.workspaceContent?.workspace.id == id, "the window did not show the workspace in this turn")
            if underASelectionHold {
                coordinator.holdUntilShown(in: window) // the pane's selection shows a terminal whose surface comes later (PaneSelectionPresenter)
                #expect(coordinator.isHolding(in: window), "the test needs the selection's hold open as the line is typed")
            }
            #expect(controller.focus.currentState().resolved == .terminal(pane: right.pane, tab: right.tab),
                    "the cold workspace's focus is not its remembered terminal: \(controller.focus.state.resolved)")
            #expect(!services.cache.hasContent(for: right.tab), "the focused terminal's surface already shows: the test types too late")
            if clearingFirst {
                let control = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control],
                                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                            context: nil, characters: "\u{0C}", charactersIgnoringModifiers: "l",
                                                            isARepeat: false, keyCode: 37))
                if !services.keyRouter.interceptKeyDown(control, in: window) { window.sendEvent(control) }
            }
            for character in "echo f4\(nonce)x$((6*7))\r" {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                          context: nil, characters: String(character), charactersIgnoringModifiers: String(character),
                                                          isARepeat: false, keyCode: character == "\r" ? 36 : 0))
                if !services.keyRouter.interceptKeyDown(event, in: window) { window.sendEvent(event) }
            }

            let ran = try? await connection.request(WaitForTextRequest(surface: right.surface, pattern: "f4\(nonce)x42", timeoutMs: 15_000),
                                                    timeout: .seconds(20))
            if underASelectionHold {
                #expect(!services.cache.hasContent(for: right.tab), "the focused terminal's surface showed before the bound: the test did not hold its frames")
                services.presentation.frames = clock
                frames.fire()
            }
            let rightScreen = (try? await connection.request(ReadScreenRequest(surface: right.surface), timeout: .seconds(5)))?.text ?? "unreadable"
            let leftScreen = (try? await connection.request(ReadScreenRequest(surface: left.surface), timeout: .seconds(5)))?.text ?? "unreadable"
            #expect(ran?.matched == true, "the line typed as the workspace showed never ran whole in its focused terminal: \(rightScreen)\n\(describe())")
            #expect(rightScreen.contains("echo f4\(nonce)x$((6*7))"), "the focused terminal's line is not the typed line, in order: \(rightScreen)")
            #expect(!leftScreen.contains("f4\(nonce)"), "keys typed for the focused terminal reached the other one: \(leftScreen)")
            if clearingFirst {
                #expect(!rightScreen.contains("ready9"), "the Ctrl-L typed first never reached the focused terminal (its screen was not cleared): \(rightScreen)")
            }
        }
    }

    /// Review of #32352: Cmd-N, a line typed for the new workspace, then a click (the person left it), then the create's
    /// reply, and the window shows the workspace one frame later (the store applies daemon events once per frame). The
    /// line was typed for that workspace and it opens: the line runs in its terminal. Before, the flush no longer waited
    /// for a workspace the person left, and dropped the line in the reply's turn.
    @Test func aLineTypedForANewWorkspaceBeforeTheClickRunsThereWhenItShowsAFrameAfterTheReply() async throws {
        try await PinnedPageTests.withApp(heldKeyReplay: { event, window, router in
            if !router.interceptKeyDown(event, in: window) { window.sendEvent(event) }
        }) { services, connection in
            try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            let daemon = controller.content?.daemon ?? services.daemon
            @MainActor func describe() -> String {
                "window shows \(controller.focus.currentState().topology.workspace ?? "-"), focus \(controller.focus.state.resolved), first responder \(String(describing: window.firstResponder))"
            }
            // Two workspaces with a terminal each; the window shows the first one.
            let first = try #require(await services.windows.createWorkspace(into: controller.state.id))
            let made = try #require(await services.windows.createWorkspace(into: controller.state.id))
            try await PinnedPageTests.until({ daemon.store.firstTerminalTab(ofWorkspace: made) != nil },
                                            report: { "the new workspace never had a terminal: \(describe())" })
            let surface = try #require(daemon.store.firstTerminalTab(ofWorkspace: made)?.surface)
            try await connection.send(surface, text: "echo ready$((3*3))\r")
            let ready = try? await connection.request(WaitForTextRequest(surface: surface, pattern: "ready9", timeoutMs: 20_000), timeout: .seconds(25))
            try #require(ready?.matched == true, "the new workspace's shell never answered")
            try await PinnedPageTests.until({
                if controller.focus.currentState().topology.workspace != first { services.windows.show(workspaceID: first, in: controller.state) }
                return controller.focus.currentState().topology.workspace == first
            }, report: { "waiting for the first workspace: \(describe())" })
            let coordinator = services.keyRouter.creationInputCoordinator
            try await PinnedPageTests.until({ !coordinator.isHolding(in: window) }, report: { "an earlier hold never ended" })
            coordinator.holdLimit = .seconds(5)

            // Cmd-N: the person's new workspace (its create is the one above), and a line typed for it.
            let ticket = try #require(coordinator.beginWorkspace(in: controller), "the person's new workspace opened no key hold")
            let nonce = String(UInt32.random(in: 100_000...999_999))
            for character in "echo nw\(nonce)x$((6*7))\r" {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                          context: nil, characters: String(character), charactersIgnoringModifiers: String(character),
                                                          isARepeat: false, keyCode: character == "\r" ? 36 : 0))
                #expect(services.keyRouter.interceptKeyDown(event, in: window), "the hold did not take a key typed for the new workspace")
            }
            // The person clicks (they left it), then the reply comes while the window does not show the workspace yet.
            let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 300, y: 300), modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            coordinator.personActed(in: window, event: click)
            coordinator.resolve(ticket, landed: true, workspace: made, in: window)
            try await Task.sleep(for: .milliseconds(100)) // the reply's turn and the flush it schedules pass first
            services.windows.show(workspaceID: made, in: controller.state) // the frame after: the window shows it

            let ran = try? await connection.request(WaitForTextRequest(surface: surface, pattern: "nw\(nonce)x42", timeoutMs: 15_000), timeout: .seconds(20))
            let screen = (try? await connection.request(ReadScreenRequest(surface: surface), timeout: .seconds(5)))?.text ?? "unreadable"
            #expect(ran?.matched == true, "the line typed for the new workspace before the click never ran there: \(screen.suffix(300))\n\(describe())")
        }
    }
}
