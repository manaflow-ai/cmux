import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A prewarmed workspace mounts its views in the window with `isHidden == false` and
/// `isParkedOffScreen == true` (`WindowController+Parking`, `addPrewarmedSubview`).
/// While parked, `CEFTabContentView.viewDidMoveToWindow()` skips `contentDidAppear` so
/// the shared `CEFHostView` is not attached yet. Showing that workspace later calls
/// `setParked(false)` (`notifyParkingChange()`) while `isHidden` is already `false`,
/// so AppKit never calls `viewDidUnhide()`. `CEFTabContentView.parkingDidChange()`
/// must present the tab on unpark (and conceal it on park) so a cold prewarmed chat
/// never renders blank until a tab switch.
@MainActor
@Suite(.serialized, .closesItsWindows) struct CEFParkedWorkspaceRevealTests {
    final class MockParkedWorkspace: NSView, ParkingContainer {
        var isParkedOffScreen = false

        func setParked(_ parked: Bool) {
            guard parked != isParkedOffScreen else { return }
            isParkedOffScreen = parked
            notifyParkingChange()
        }
    }

    /// `CEFTab` and `CEFPaneHost` hold their runtime `unowned`. A local runtime is freed when the test returns while
    /// the closed window, its views and work they queued still reach the tab, whose next read of `runtime` aborts
    /// ("read an unowned reference but object ... was already destroyed", signal 6 that cut a whole shard short).
    /// Each test's runtime, host and tabs stay alive to the end of the run, as `CEFParkedShowTests.Rig` does.
    static var kept: [AnyObject] = []

    @Test func unparkingPrewarmedWorkspacePresentsCEFHostViewWithoutUnhide() {
        let runtime = CEFRuntime(libraryLoader: { _ in .failure(.notEmbedded) })
        Self.kept.append(runtime)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "parked-ws-pane"), profile: .default),
                               runtime: runtime)
        let tab = CEFTab(id: BrowserTabID(rawValue: "parked-ws-tab"), profile: .default, host: host, runtime: runtime)
        host.add(tab)
        Self.kept.append(contentsOf: [host, tab] as [AnyObject])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1289, height: 850),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let workspace = MockParkedWorkspace(frame: NSRect(x: 0, y: 0, width: 1289, height: 850))
        workspace.setParked(true)
        window.contentView?.addSubview(workspace)

        // Mount CEFTabContentView inside the parked, unhidden workspace (exact prewarm state).
        let container = tab.container
        container.frame = workspace.bounds
        workspace.addSubview(container)

        #expect(container.window === window)
        #expect(container.isHiddenOrHasHiddenAncestor == false)
        #expect(container.isParkedOrHasParkedAncestor == true)
        #expect(host.hostView.superview == nil)
        #expect(host.visibleTab == nil)
        #expect(!tab.isShown)

        // Unpark the workspace without changing `isHidden` (it was already false, so viewDidUnhide never runs).
        workspace.setParked(false)

        #expect(container.isParkedOrHasParkedAncestor == false)
        #expect(host.hostView.superview === container)
        #expect(host.visibleTab === tab)
        #expect(host.hostView.isHidden == false)
        #expect(host.hostView.frame.size == container.bounds.size)
        #expect(tab.isShown)

        // Even while visibleTab is set, a parked ancestor keeps isShown false so it cannot steal keyboard focus.
        workspace.isParkedOffScreen = true
        #expect(!tab.isShown)
        workspace.isParkedOffScreen = false
        #expect(tab.isShown)

        // Re-parking conceals the tab again.
        workspace.setParked(true)
        #expect(host.visibleTab == nil)
        #expect(!tab.isShown)
    }

    @Test func hiddenSiblingTabStaysConcealedWhenParkedWorkspaceUnparks() {
        let runtime = CEFRuntime(libraryLoader: { _ in .failure(.notEmbedded) })
        Self.kept.append(runtime)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "parked-sibling-pane"), profile: .default),
                               runtime: runtime)
        let active = CEFTab(id: BrowserTabID(rawValue: "parked-active"), profile: .default, host: host, runtime: runtime)
        let background = CEFTab(id: BrowserTabID(rawValue: "parked-bg"), profile: .default, host: host, runtime: runtime)
        host.add(active)
        host.add(background)
        Self.kept.append(contentsOf: [host, active, background] as [AnyObject])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let workspace = MockParkedWorkspace(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        workspace.setParked(true)
        window.contentView?.addSubview(workspace)

        active.container.frame = workspace.bounds
        background.container.frame = workspace.bounds
        background.container.isHidden = true
        workspace.addSubview(active.container)
        workspace.addSubview(background.container)

        workspace.setParked(false)
        #expect(host.visibleTab === active)
        #expect(host.hostView.superview === active.container)
        #expect(!background.isShown)
    }

    @Test func setContentVisibleTrueBackstopPresentsMissingHostViewWhenContainerIsVisible() {
        let runtime = CEFRuntime(libraryLoader: { _ in .failure(.notEmbedded) })
        Self.kept.append(runtime)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "backstop-pane"), profile: .default),
                               runtime: runtime)
        let tab = CEFTab(id: BrowserTabID(rawValue: "backstop-tab"), profile: .default, host: host, runtime: runtime)
        host.add(tab)
        Self.kept.append(contentsOf: [host, tab] as [AnyObject])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let container = tab.container
        container.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        window.contentView?.addSubview(container)

        // Simulate a host that was concealed while the container stayed in-window and visible.
        host.conceal(tab)
        host.hostView.removeFromSuperview()
        tab.setContentVisible(false)
        #expect(host.hostView.superview == nil)
        #expect(host.visibleTab == nil)

        tab.setContentVisible(true)
        #expect(host.hostView.superview === container)
        #expect(host.visibleTab === tab)
        #expect(host.hostView.isHidden == false)
    }

    @Test func setContentVisibleTrueDoesNotShowBrowserWhileAwaitsWindowMove() {
        let runtime = CEFRuntime(libraryLoader: { _ in .failure(.notEmbedded) })
        Self.kept.append(runtime)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "move-guard-pane"), profile: .default),
                               runtime: runtime)
        let tab = CEFTab(id: BrowserTabID(rawValue: "move-guard-tab"), profile: .default, host: host, runtime: runtime)
        host.add(tab)
        Self.kept.append(contentsOf: [host, tab] as [AnyObject])
        tab.attach(browser: 42)
        tab.awaitsWindowMove = true

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let container = tab.container
        container.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView?.addSubview(container)

        tab.setContentVisible(false)
        host.hostView.isHidden = true
        #expect(host.hostView.layerHosting.browser == nil)

        // While awaiting window move, unhiding must not bind the source window's browser into hostView.
        tab.setContentVisible(true)
        #expect(host.hostView.layerHosting.browser == nil)
    }
}
