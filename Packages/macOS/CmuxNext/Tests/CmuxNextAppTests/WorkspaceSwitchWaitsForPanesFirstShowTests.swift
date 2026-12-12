import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// A click on a workspace not shown since launch showed its tab rows over empty panes: each pane's selected tab gets
/// its view on a later frame (one new page or surface a frame), and the window found no page to wait for, so the
/// workspace it showed left in the click's turn. A chat then first painted on screen, so it faded in as well.
///
/// The window counts a shown pane that has a selected tab and no view yet as not painted: the workspace it showed
/// stays until every such pane showed a view and the pages made then painted (or the hold's own limit). These count,
/// from the switch on, the turns the new workspace is on screen with a pane that shows nothing (0), and the chats
/// that fade in after their workspace showed (0).
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceSwitchWaitsForPanesFirstShowTests {
    typealias Rig = WorkspaceSwitchRedrawHoldTests

    /// A pane of a workspace not shown since launch: a selected tab, and no view for it until a later frame makes one.
    final class ColdPane: NSView, PaneFirstShowPending {
        private(set) var awaitsFirstShow = true
        private var waiting: [() -> Void] = []

        func whenFirstShown(_ body: @escaping () -> Void) { if awaitsFirstShow { waiting.append(body) } else { body() } }

        /// The frame that makes its view: the pane shows it.
        func show(_ view: NSView) {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            awaitsFirstShow = false
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
        }
    }

    /// A page that never painted and has a picture of itself to show until it does.
    final class PicturedPage: NSView, PaneFirstPaintGated {
        var awaitsFirstPaint = true
        func whenFirstPainted(_ body: @escaping () -> Void) {}
        func standInUntilPainted() -> Bool { true }
    }

    /// A page in Chromium: in place under a clear view it is told hidden and draws no frame, so a hold has it draw
    /// out of sight and puts it back when it ends.
    final class UnseenPage: NSView, PaneFirstPaintGated, PanePaintHoldUnseen {
        private(set) var awaitsFirstPaint = true
        private(set) var askedUnseen = 0, broughtBack = 0
        private var waiting: [() -> Void] = []

        func whenFirstPainted(_ body: @escaping () -> Void) { if awaitsFirstPaint { waiting.append(body) } else { body() } }
        func drawUnseenForPaintHold() -> Bool {
            askedUnseen += 1
            return true
        }

        func endDrawingUnseen() { broughtBack += 1 }

        func paint() {
            awaitsFirstPaint = false
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
        }
    }

    /// No daemon: nothing here gets as far as a handshake.
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A workspace whose layout is `panes` side by side.
    static func workspace(_ panes: [NSView]) -> WorkspaceContentView {
        let view = Rig.workspace(panes[0])
        for pane in panes.dropFirst() { view.layoutView.addSubview(pane) }
        return view
    }

    /// Switches to `view` and lays the window out, its panes side by side in it.
    static func switchTo(_ view: WorkspaceContentView, in root: WindowRootView) {
        root.show(view)
        Rig.settle(root)
        if let host = view.superview { view.frame = host.bounds }
        let panes = view.layoutView.subviews, bounds = view.layoutView.bounds
        for (index, pane) in panes.enumerated() {
            pane.autoresizingMask = []
            pane.frame = NSRect(x: bounds.width * CGFloat(index) / CGFloat(panes.count), y: 0, width: bounds.width / CGFloat(panes.count), height: bounds.height)
        }
    }

    /// The new workspace is on screen with a pane that shows nothing.
    static func showsAnEmptyPane(_ view: WorkspaceContentView, _ panes: [ColdPane]) -> Bool {
        !view.isHidden && view.alphaValue > 0 && panes.contains { $0.awaitsFirstShow }
    }

    @Test func aWorkspaceWhosePaneHasNoViewYetStaysUnseenUntilThatPaneShowsOne() {
        let (window, root) = Rig.root()
        defer { window.close() }
        let pane = ColdPane()
        let old = Rig.workspace(Rig.DrawnPage()), cold = Self.workspace([pane])
        Rig.show(old, in: root)
        Self.switchTo(cold, in: root)
        #expect(!Self.showsAnEmptyPane(cold, [pane]), "the window showed the workspace over a pane with no view yet")
        #expect(!old.isHidden && old.alphaValue == 1, "the workspace it showed stays on screen meanwhile")
        pane.show(NSView())
        #expect(cold.alphaValue == 1, "its pane showed a view with nothing to paint: the workspace shows in that turn")
        #expect(old.isHidden)
    }

    @Test func sixPanesAreEachWaitedFor() {
        let (window, root) = Rig.root()
        defer { window.close() }
        let panes = (0..<6).map { _ in ColdPane() }
        let old = Rig.workspace(Rig.DrawnPage()), cold = Self.workspace(panes)
        Rig.show(old, in: root)
        Self.switchTo(cold, in: root)
        var emptyTurns = 0, showsBeforeSeen = 0
        for pane in panes {
            if Self.showsAnEmptyPane(cold, panes) { emptyTurns += 1 }
            if cold.alphaValue == 0 { showsBeforeSeen += 1 }
            pane.show(NSView())
        }
        #expect(emptyTurns == 0, "turns the workspace was on screen with an empty pane: \(emptyTurns)")
        #expect(showsBeforeSeen == 6, "the workspace showed after \(showsBeforeSeen) of its 6 panes had a view")
        #expect(cold.alphaValue == 1)
        #expect(old.isHidden)
    }

    /// The chat is made under the hold and paints under it: its loading state leaves in one step (0 fading), then the
    /// workspace shows. A chat that first paints on screen fades (`AgentPaneColdChatRevealTests`), which is what showed
    /// after the empty pane.
    @Test func aChatMadeUnderTheHoldIsWholeInTheFrameItsWorkspaceShows() async throws {
        let (window, root) = Rig.root()
        defer { window.close() }
        let pane = ColdPane()
        let old = Rig.workspace(Rig.DrawnPage()), cold = Self.workspace([pane])
        Rig.show(old, in: root)
        Self.switchTo(cold, in: root)
        let chat = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(URL(filePath: "/dev/null"))))
        pane.show(chat)
        #expect(cold.alphaValue == 0, "the workspace showed over a chat that has drawn no frame")
        #expect(!old.isHidden, "the workspace it showed stays until the chat painted")
        _ = await chat.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(chat.loadingView.leftFading == false, "fading: the chat faded in after its workspace showed")
        #expect(cold.alphaValue == 1, "the chat painted: its workspace shows in that turn")
        #expect(old.isHidden)
    }

    /// Asked at its own pane's first show, not when the last pane showed: a page that draws no frame until then
    /// cannot have painted by then, and the hold would run to its limit.
    @Test func aPageMadeUnderTheHoldDrawsOutOfSightFromItsOwnPanesFirstShow() {
        let (window, root) = Rig.root()
        defer { window.close() }
        let first = ColdPane(), second = ColdPane(), page = UnseenPage()
        let old = Rig.workspace(Rig.DrawnPage()), cold = Self.workspace([first, second])
        Rig.show(old, in: root)
        Self.switchTo(cold, in: root)
        first.show(page)
        #expect(page.askedUnseen == 1, "asked to draw out of sight \(page.askedUnseen) times while another pane still waits for its view")
        second.show(NSView())
        #expect(cold.alphaValue == 0, "the workspace showed over a page that has drawn no frame")
        #expect(page.broughtBack == 0)
        page.paint()
        #expect(page.broughtBack == 1, "the page is back in place in the turn its workspace shows: \(page.broughtBack)")
        #expect(cold.alphaValue == 1)
        #expect(old.isHidden)
    }

    /// The hold's short limit ends it once every waiting page shows a picture of itself. A pane with no view has none.
    @Test func aPaneWithNoViewYetHasNoPictureToStandIn() {
        let pane = ColdPane(), page = PicturedPage()
        let cold = Self.workspace([pane, page])
        #expect(!PanePaintHold.standsIn(cold), "the hold would end on its short limit over an empty pane")
        pane.show(NSView())
        #expect(PanePaintHold.standsIn(cold), "every pane has a view and the one unpainted page shows its picture")
    }

    @Test func aPaneOutOfSightIsNotWaitedFor() {
        let (window, root) = Rig.root()
        defer { window.close() }
        let pane = ColdPane()
        pane.isHidden = true
        let old = Rig.workspace(Rig.DrawnPage()), cold = Self.workspace([pane])
        Rig.show(old, in: root)
        Self.switchTo(cold, in: root)
        #expect(cold.alphaValue == 1, "a hidden pane (another tab's, a covered one) held the switch")
        #expect(old.isHidden)
    }

    /// The pane's own answer: a selected tab and nothing in its content area. A saved frame shown ahead of the
    /// terminal's surface is something, and so is any view it shows.
    @Test func aPaneAwaitsItsFirstShowOnlyWithASelectedTabAndNothingInItsContentArea() {
        _ = NSApplication.shared
        let empty = PaneContentView(stripModel: TabStripModel())
        #expect(!empty.awaitsFirstShow, "a pane with no tab waits for no view")
        let tab = TabID("a")
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: tab, title: "A")], selectedID: tab))
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.layoutSubtreeIfNeeded()
        #expect(pane.awaitsFirstShow)
        var answers = 0
        pane.whenFirstShown { answers += 1 }
        #expect(answers == 0)
        let ahead = NSView(), first = NSView()
        pane.contentHost.addSubview(ahead)
        #expect(!pane.awaitsFirstShow, "a saved frame shown ahead is a picture of the tab")
        ahead.removeFromSuperview()
        #expect(pane.awaitsFirstShow)
        pane.show(first)
        #expect(pane.content === first)
        #expect(!pane.awaitsFirstShow)
        #expect(answers == 1, "the pane's first view answered \(answers) times")
        pane.whenFirstShown { answers += 1 }
        #expect(answers == 2, "a pane that shows a view answers at once")
    }
}
