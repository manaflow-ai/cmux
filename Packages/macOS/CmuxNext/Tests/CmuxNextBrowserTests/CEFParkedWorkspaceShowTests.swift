import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Prewarmed workspaces (`WindowController+Parking`), reserved Cmd-N workspaces (`WindowController`), and prewarmed
/// MultiView companions (`WindowController+MultiView`) mount off screen with `setParked(true)` and `addPrewarmedSubview`
/// (`alphaValue = 0`, `isHidden = false`). Their `CEFTabContentView`s enter the window while parked, so
/// `viewDidMoveToWindow` skips `contentDidAppear`. Showing that workspace calls `setParked(false)` without toggling
/// `isHidden` (AppKit sends no `viewDidUnhide`), so `CEFTabContentView.parkingDidChange` must present the tab on unpark
/// and conceal it on park; otherwise every Chromium pane in those workspaces opens blank until a workspace switch hides
/// and unhides it (https://github.com/manaflow-ai/cmux/issues/76216).
@MainActor @Suite(.serialized, .closesItsWindows)
struct CEFParkedWorkspaceShowTests {
    private final class TestParkingContainer: NSView, ParkingContainer {
        var isParkedOffScreen = true

        func setParked(_ parked: Bool) {
            guard parked != isParkedOffScreen else { return }
            isParkedOffScreen = parked
            if !parked { alphaValue = 1 }
            notifyParkingChange()
        }
    }

    private final class PageTracker: NSObject {
        var reads: [CEFHostGeometry] = []
        private let view: CEFHostView

        init(_ view: CEFHostView) {
            self.view = view
            super.init()
            view.postsFrameChangedNotifications = true
            for name in [CEFHostView.geometryDidChange, NSView.frameDidChangeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(read), name: name, object: view)
            }
        }

        @objc private func read() {
            reads.append(CEFHostGeometry(of: view))
        }
    }

    private func makeHost(_ runtime: CEFRuntime) -> CEFPaneHost {
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        host.endOfTurn = { $0() }
        return host
    }

    @Test func aTabInAParkedWorkspacePresentsOnUnparkAndConcealsOnPark() throws {
        let (runtime, root) = try CEFDeferredTabShowTests.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = makeHost(runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(tab)

        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = rootView

        let parked = TestParkingContainer(frame: rootView.bounds)
        parked.isParkedOffScreen = true
        rootView.addPrewarmedSubview(parked)
        tab.container.frame = parked.bounds
        parked.addSubview(tab.container)
        #expect(host.visibleTab == nil, "setup: parked tab must not present while its workspace is parked")
        #expect(host.hostView.superview == nil)
        #expect(!tab.isShown)

        // Show the prewarmed workspace: frame moves into bounds and setParked(false) fires without changing isHidden.
        parked.frame = rootView.bounds
        parked.setParked(false)
        #expect(host.visibleTab === tab, "unparking a prewarmed workspace left the Chromium tab unpresented (blank pane)")
        #expect(host.hostView.superview === tab.container, "unparking did not install CEFHostView into CEFTabContentView")
        #expect(!host.hostView.isHidden)
        #expect(host.deferredCreations.contains { $0.tab === tab }, "unparking did not schedule browser creation for a cold tab")

        // Verify a live browser (like a Chromium PageWebView chat or New Tab) is shown and placed on unpark.
        host.createDeferred()
        runtime.handle(.afterCreated(browser: 10, request: try #require(runtime.pendingWindows.keys.first), window: 1))
        #expect(tab.browserID == 10)
        #expect(tab.isShown)

        // Re-parking without hiding conceals the tab cleanly; unparking again re-presents and places it.
        parked.setParked(true)
        #expect(host.visibleTab == nil, "parking without hiding must conceal the tab")
        #expect(!tab.isShown)
        let tracker = PageTracker(host.hostView)
        parked.setParked(false)
        #expect(host.visibleTab === tab)
        #expect(host.hostView.superview === tab.container)
        #expect(host.hostView.layerHosting.browser == 10)
        #expect(tracker.reads.last == CEFHostGeometry(of: host.hostView))
        #expect(tab.isShown)

        // Even while visibleTab is set, a parked ancestor keeps isShown false so it cannot steal keyboard focus.
        parked.isParkedOffScreen = true
        #expect(!tab.isShown, "a tab under a parked container must not count as shown")
        parked.isParkedOffScreen = false
        #expect(tab.isShown)
    }

    @Test func aHiddenBackgroundTabStaysConcealedWhenItsParkedWorkspaceUnparks() throws {
        let (runtime, root) = try CEFDeferredTabShowTests.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = makeHost(runtime)
        let active = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        let background = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(active)
        host.add(background)

        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = rootView

        let parked = TestParkingContainer(frame: rootView.bounds)
        parked.isParkedOffScreen = true
        rootView.addPrewarmedSubview(parked)
        active.container.frame = parked.bounds
        background.container.frame = parked.bounds
        background.container.isHidden = true
        parked.addSubview(active.container)
        parked.addSubview(background.container)

        parked.frame = rootView.bounds
        parked.setParked(false)
        #expect(host.visibleTab === active, "unparking must present the selected tab")
        #expect(host.hostView.superview === active.container)
        #expect(host.deferredCreations.contains { $0.tab === active })
        #expect(!host.deferredCreations.contains { $0.tab === background }, "a hidden sibling tab must stay concealed on unpark")
    }
}
