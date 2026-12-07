import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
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
@Suite(.serialized) struct CEFParkedWorkspaceRevealTests {
    final class MockParkedWorkspace: NSView, ParkingContainer {
        var isParkedOffScreen = false

        func setParked(_ parked: Bool) {
            guard parked != isParkedOffScreen else { return }
            isParkedOffScreen = parked
            notifyParkingChange()
        }
    }

    @Test func unparkingPrewarmedWorkspacePresentsCEFHostViewWithoutUnhide() {
        let runtime = CEFRuntime(libraryLoader: { _ in .failure(.notEmbedded) })
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "parked-ws-pane"), profile: .default),
                               runtime: runtime)
        let tab = CEFTab(id: BrowserTabID(rawValue: "parked-ws-tab"), profile: .default, host: host, runtime: runtime)
        host.add(tab)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1289, height: 850),
                              styleMask: [.titled], backing: .buffered, defer: false)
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

        // Unpark the workspace without changing `isHidden` (it was already false, so viewDidUnhide never runs).
        workspace.setParked(false)

        #expect(container.isParkedOrHasParkedAncestor == false)
        #expect(host.hostView.superview === container)
        #expect(host.visibleTab === tab)
        #expect(host.hostView.isHidden == false)
        #expect(host.hostView.frame.size == container.bounds.size)

        // Re-parking conceals the tab again.
        workspace.setParked(true)
        #expect(host.visibleTab == nil)
    }

    @Test func setContentVisibleTrueBackstopPresentsMissingHostViewWhenContainerIsVisible() {
        let runtime = CEFRuntime(libraryLoader: { _ in .failure(.notEmbedded) })
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "backstop-pane"), profile: .default),
                               runtime: runtime)
        let tab = CEFTab(id: BrowserTabID(rawValue: "backstop-tab"), profile: .default, host: host, runtime: runtime)
        host.add(tab)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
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
}
