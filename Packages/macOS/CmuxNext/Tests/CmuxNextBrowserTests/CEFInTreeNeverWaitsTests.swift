import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import QuartzCore
import Testing

/// An in-tree page (fork API 36) asks its window to hold nothing on any resize, as a layer-hosted page does
/// (``ResizeNeverWaitsTests``): the user's rule (2026-11-28), "resizing windows or panes should never be blocked by waiting
/// for something for any reason". A resize fence holds the window's commit for the page's frame, and the next step's
/// drawing then waits for that held commit on the main thread. A page that draws late trails its pane instead.
///
/// The page here is stalled: the fork takes every fence and never reports. The window is real, ordered in at an
/// offscreen position, so a fence makes a real Core Animation port.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFInTreeNeverWaitsTests {
    @MainActor final class StalledFork {
        private(set) var fences = 0
        let page = NSView()
        var calls: CEFInTreeCalls {
            CEFInTreeCalls(setInTreeHosting: { [self] _, container in container == nil ? nil : page },
                           contentView: { [self] _ in page },
                           resizeFence: { [self] _, _, _, _ in fences += 1; return true })
        }
    }

    @Test func anInTreePageAsksItsWindowToHoldNothingOnAnyResize() {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        defer { window.close() }
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(host)
        // Ordered in (never key or main: no focus moves) so the window has a render server context.
        window.orderFrontRegardless()
        let asks = ResizeNeverWaitsTests.FenceAsks()
        let hosting = CEFInTreeHosting(schedule: { $0() }, resizeFences: CEFResizeFences(makePort: { layer in
            asks.asks += 1
            let port = CEFResizeFence.createFencePort(layer: layer)
            if port != nil { asks.ports += 1 }
            return port
        }))
        hosting.view = host
        let fork = StalledFork()
        #expect(hosting.pageWindowCreated(browser: 4, calls: fork.calls), "SETUP: in-tree hosting refused the page")
        #expect(hosting.isInTree, "SETUP: the page is not in the tree")
        // A divider drag: the page's view takes a new size each frame, the window keeps its own.
        for index in 0..<10 {
            host.setFrameSize(NSSize(width: 400 - CGFloat(index % 5) * 8, height: 300))
            hosting.pageViewResized()
            CATransaction.flush()
            CFRunLoopRunInMode(.defaultMode, 0.005, false)
        }
        // The window itself takes a new size.
        window.setContentSize(NSSize(width: 520, height: 360))
        hosting.pageViewResized()
        CFRunLoopRunInMode(.defaultMode, 0.005, false)
        #expect(asks.asks == 0, "11 resizes asked the in-tree page's window for a resize fence \(asks.asks) times (\(asks.ports) real ports)")
        #expect(fork.fences == 0, "the stalled in-tree page was handed \(fork.fences) fences")
    }
}
