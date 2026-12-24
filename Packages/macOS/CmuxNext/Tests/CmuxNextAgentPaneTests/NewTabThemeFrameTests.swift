#if DEBUG
import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

/// Cmd-N's reserved workspace waits out of sight with its New Tab page drawn. A theme change reached that page, which
/// drew nothing there, so the next Cmd-N showed its frame of the old theme first (seen in DEV builds of 2026-12-24).
@Suite(.serialized, .closesItsWindows)
@MainActor
struct NewTabThemeFrameTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class Workspace: NSView, ParkingContainer {
        var isParkedOffScreen = true
    }

    @MainActor
    private final class Frames {
        var asked: [() -> Void] = []
        func draw() { if !asked.isEmpty { asked.removeFirst()() } }
    }

    private func makePage(parked: Bool) throws -> (workspace: Workspace, view: AgentPaneView, frames: Frames) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent, cwd: "/theme-frame"))
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, testRoot: true, chromium: nil))
        let workspace = Workspace(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        workspace.isParkedOffScreen = parked
        view.frame = workspace.bounds
        workspace.addSubview(view)
        model.hasHandshake = true
        model.markPainted()
        let frames = Frames()
        view.redraw.nextFrameOverride = { frames.asked.append($0) }
        // No test but the limit's own runs into the limit, however slow the Mac.
        model.newTabOwedFrame.themeLimit = .seconds(30)
        return (workspace, view, frames)
    }

    /// The page takes a theme it did not have, as the app gives it (``AgentPaneView/applyTheme(force:)``).
    private func changeTheme(of view: AgentPaneView) {
        view.deliveredThemeScript = "another theme's"
        view.applyTheme()
    }

    @Test func aThemeTakenInAParkedWorkspaceHoldsItsKeyUntilThePageDrewInIt() throws {
        let (workspace, view, frames) = try makePage(parked: true)
        let firstFrame = WorkspaceFirstFrame(of: workspace)
        #expect(!firstFrame.awaits(resized: false, prerendered: true), "a workspace drawn ahead waits with nothing new to draw")
        changeTheme(of: view)
        #expect(view.owesThemeFrame)
        #expect(!frames.asked.isEmpty, "the page is not asked to draw where it waits: the next Cmd-N would wait for it")
        #expect(firstFrame.awaits(resized: false, prerendered: true), "Cmd-N shows the frame of the old theme")
        var shown = false
        firstFrame.whenReady { shown = true }
        frames.draw() // a frame that may have been on its way before the theme
        #expect(!shown, "shown on a frame that can be the old theme's")
        frames.draw()
        #expect(shown, "the page drew in the theme and the workspace still waits")
        #expect(!view.owesThemeFrame && !firstFrame.awaits(resized: false, prerendered: true))
    }

    @Test func theLastOfTwoThemesIsTheOneDrawn() throws {
        let (_, view, frames) = try makePage(parked: true)
        changeTheme(of: view)
        frames.draw()
        changeTheme(of: view)
        frames.draw() // the second frame of the first theme, or the first of the second
        #expect(view.owesThemeFrame, "the first theme's frame paid for the second theme")
        while !frames.asked.isEmpty { frames.draw() }
        #expect(!view.owesThemeFrame)
    }

    @Test func aPageOnScreenOwesNothing() throws {
        let (_, view, _) = try makePage(parked: false)
        changeTheme(of: view)
        #expect(!view.owesThemeFrame, "a page on screen draws the theme by itself")
    }

    @Test func aPageThatNeverDrawsHoldsTheKeyForItsLimitOnly() async throws {
        let (workspace, view, _) = try makePage(parked: true)
        view.model.newTabOwedFrame.themeLimit = .milliseconds(1)
        changeTheme(of: view)
        await withCheckedContinuation { done in WorkspaceFirstFrame(of: workspace).whenReady { done.resume() } }
        #expect(!view.owesThemeFrame)
    }
}
#endif
