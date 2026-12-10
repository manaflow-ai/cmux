import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import QuartzCore
import Testing

/// The user's rule (2026-11-28): "resizing windows or panes should never be blocked by waiting for something for any
/// reason", and no frame where the pointer moved may miss the divider or the window edge. A page that draws late may
/// trail its pane; the window and the divider never wait for it.
///
/// A resize fence (fork API 34, ``CEFResizeFence``) breaks it. The render server holds the window's commit until the
/// page's first frame at its new size, or this app's deadline. The main thread then waits for that held commit: the next
/// step's drawing synchronizes its backing store with the render server (`CABackingStoreSynchronize`). So a stalled
/// page holds every step of a divider drag for the whole deadline. Chrome waits for no frame on a resize inside its
/// window (`DelegatedFrameHost` embeds the new surface with a zero deadline).
///
/// These tests drive a page whose renderer is stalled: the fork takes every fence and never reports. They use a real
/// window, ordered in at an offscreen position, with a real Core Animation fence and a view drawn again at each step.
@MainActor @Suite(.serialized, .closesItsWindows) struct ResizeNeverWaitsTests {
    /// A page whose renderer never draws again: it takes every fence and never reports, and it records every
    /// pre-commit deadline it is given.
    @MainActor final class StalledPage {
        private(set) var fencesTaken = 0
        private(set) var deadlines: [Int32] = []
        var fork: CEFLayerHosting.Fork {
            CEFLayerHosting.Fork(setLayerHosting: { _, enabled in enabled ? 7 : 0 },
                                 setResizeSync: { [self] _, ms in deadlines.append(ms); return true },
                                 resizeFence: { [self] _, _, _, _ in fencesTaken += 1; return true })
        }
    }

    /// A pane's chrome drawn again at each step, through a backing store (`draw(_:)`, not `updateLayer`), as AppKit
    /// draws the window's views in its display pass.
    final class Drawn: NSView {
        private var shade: CGFloat = 0
        override var wantsUpdateLayer: Bool { false }
        override func draw(_ dirtyRect: NSRect) {
            shade = shade > 0.5 ? 0.1 : 0.9
            NSColor(white: shade, alpha: 1).setFill()
            dirtyRect.fill()
        }
    }

    /// Every time a resize opened (or tried to open) a fence on the window, and how many of those made a real port
    /// (the window's render server context makes one).
    @MainActor final class FenceAsks {
        var asks = 0
        var ports = 0
    }

    @MainActor final class Rig {
        let window: NSWindow
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let drawn = Drawn(frame: NSRect(x: 0, y: 300, width: 800, height: 40))
        let page = StalledPage()
        let fences = FenceAsks()
        let hosting: CEFLayerHosting

        /// `joinsFences`: the app's decision with no environment (off) unless a test passes the measured arm's. The
        /// pre-commit deadlines are 0, the app's default, whatever `CMUX_CEF_*_RESIZE_SYNC_MS` the test run has.
        /// `makesPorts`: false counts each fence ask and makes no fence, so no real fence or its wall-clock deadline
        /// outlives the test (the process-wide `CEFHostView.trackerStats` other suites read).
        init(withPage: Bool, joinsFences: Bool = CEFLayerHosting.resizeFenceOn(in: [:]), makesPorts: Bool = true) {
            window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 340),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView?.wantsLayer = true
            host.wantsLayer = true
            window.contentView?.addSubview(host)
            window.contentView?.addSubview(drawn)
            let counted = fences
            let resizeFences = CEFResizeFences(makePort: { layer in
                counted.asks += 1
                guard makesPorts else { return nil }
                let port = CEFResizeFence.createFencePort(layer: layer)
                if port != nil { counted.ports += 1 }
                return port
            })
            hosting = CEFLayerHosting(isEnabled: { withPage }, schedule: { $0() },
                                      makePage: { CEFHostedPageView(frame: $0, makeLayerHost: { _ in CALayer() }) },
                                      liveResizeDeadlineMs: { 0 }, dragResizeDeadlineMs: { 0 },
                                      refreshIntervals: { [1.0 / 60] }, resizeFences: resizeFences,
                                      joinsFences: joinsFences)
            hosting.view = host
            hosting.pageWindowCreated(browser: 3, fork: page.fork)
            // Ordered in (never key or main: no focus moves) so the window has a render server context.
            window.orderFrontRegardless()
            settle()
        }

        var asks: Int { fences.asks }
        var ports: Int { fences.ports }

        /// Ends the run loop turn: AppKit's display pass and Core Animation's commit run in it.
        func settle() { CFRunLoopRunInMode(.defaultMode, 0.005, false) }

        /// One resize step of a drag: the page's view takes a new size, the chrome draws again, and the turn ends.
        /// Returns the step's main-thread time in ms.
        func step(_ index: Int) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            host.setFrameSize(NSSize(width: 400 + CGFloat(index % 7) * 6, height: 300))
            hosting.pageViewResized()
            drawn.needsDisplay = true
            window.displayIfNeeded()
            CATransaction.flush()
            settle()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
    }

    static func p50(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }

    /// A divider drag over a stalled page asks it to hold nothing: no fence, no pre-commit deadline, so no step can
    /// wait for the page. The steps' times beside a rig with no page are printed, not judged: wall-clock time on a
    /// shared machine says nothing about the page (review of 3b4cdacd); the fence and deadline counts are the pin.
    @Test func aDividerDragOverAStalledPageAsksItToHoldNothing() {
        let none = Rig(withPage: false)
        defer { none.window.close() }
        let stalled = Rig(withPage: true)
        defer { stalled.window.close() }
        #expect(stalled.hosting.page != nil, "SETUP: the page is not hosted")
        none.hosting.paneResizeDrag(active: true)
        stalled.hosting.paneResizeDrag(active: true)
        var withoutPage: [Double] = [], withPage: [Double] = []
        for index in 0..<40 {
            withoutPage.append(none.step(index))
            withPage.append(stalled.step(index))
        }
        stalled.hosting.paneResizeDrag(active: false)
        none.hosting.paneResizeDrag(active: false)
        #expect(stalled.asks == 0, "40 divider steps asked the stalled page's window for a resize fence \(stalled.asks) times (\(stalled.ports) real ports)")
        #expect(stalled.page.fencesTaken == 0, "the stalled page was handed \(stalled.page.fencesTaken) fences")
        #expect(stalled.page.deadlines.isEmpty, "the page was given pre-commit deadlines \(stalled.page.deadlines)")
        let (a, b) = (Self.p50(withoutPage), Self.p50(withPage))
        print("divider drag over a stalled page: \(b) ms per step at p50, \(a) ms with no page (diagnostics only)")
    }

    /// The window's own live resize over a stalled page waits for nothing either. Its pane contents follow it as a
    /// divider drag does (`ScreenContentView.windowLiveResizeBegan`: each follower's `paneResizeGestureDidChange`).
    @Test func aWindowLiveResizeOverAStalledPageAsksItToHoldNothing() {
        let stalled = Rig(withPage: true)
        defer { stalled.window.close() }
        stalled.hosting.windowLiveResize(active: true)
        stalled.hosting.paneResizeDrag(active: true)
        for index in 0..<10 { _ = stalled.step(index) }
        stalled.hosting.paneResizeDrag(active: false)
        stalled.hosting.windowLiveResize(active: false)
        #expect(stalled.asks == 0, "a live resize asked for a resize fence \(stalled.asks) times")
        #expect(stalled.page.deadlines.isEmpty, "a live resize gave the page deadlines \(stalled.page.deadlines)")
    }

    /// A pane commit (a zoom, a split) over a page whose fork can take a fence opens none on the window: the page asks
    /// to join only when it may (`CEFTabContentView.commitWillResize`: `paneCommitWillResize(... && joinsResizeFence)`),
    /// and it may not by default (the rig's default is the app's decision with no environment,
    /// ``theResizeFenceIsOffByDefault()``). That the commit itself waits for no page is
    /// `CEFDeferredTabShowTests+NeverWaits`.
    @Test func aPaneCommitOverAStalledPageAsksItToHoldNothing() {
        let stalled = Rig(withPage: true)
        defer { stalled.window.close() }
        #expect(!stalled.hosting.joinsResizeFence, "a page whose fork takes fences joins the window's by default")
        stalled.hosting.paneCommitWillResize(stalled.hosting.joinsResizeFence) // what the page's commitWillResize asks
        _ = stalled.step(0)
        // A caller that marks the resize owed anyway: the hosting's own guard still asks for no fence (review of e1dc35ce).
        stalled.hosting.paneCommitWillResize(true)
        _ = stalled.step(1)
        #expect(stalled.asks == 0, "a pane commit asked for a resize fence \(stalled.asks) times")
        #expect(stalled.page.fencesTaken == 0)
    }

    /// The fence is off unless the measured arm turns it on: with no `CMUX_CEF_RESIZE_FENCE` (the default), or any
    /// value but `1`, no resize joins one. The app reads this decision once, from its own environment
    /// (``CEFLayerHosting/resizeFenceAllowed``), so the default is checked here whatever the test run's environment.
    @Test func theResizeFenceIsOffByDefault() {
        let arm = ["CMUX_CEF_RESIZE_FENCE": "1"]
        #expect(!CEFLayerHosting.resizeFenceOn(in: [:]), "with no environment the resize fence is on")
        #expect(!CEFLayerHosting.resizeFenceOn(in: ["CMUX_CEF_RESIZE_FENCE": "0"]))
        #expect(!CEFLayerHosting.resizeFenceOn(in: ["CMUX_CEF_RESIZE_FENCE": "true"]))
        #expect(CEFLayerHosting.resizeFenceOn(in: arm), "the measured arm no longer turns it on")
        // What the app reads at launch is this decision on its own environment.
        #expect(CEFLayerHosting.resizeFenceAllowed
                == CEFLayerHosting.resizeFenceOn(in: ProcessInfo.processInfo.environment))
    }

    /// The rig sees a fence when there is one: the same pane commit over the same stalled page, in the measured arm,
    /// asks the window for a fence. So the default's zero asks above are the fence being off, not a rig that cannot
    /// see one. It counts the ask and makes no fence (`makesPorts: false`): a real one, never reported by the stalled
    /// page, would expire after the test and count in the process-wide tracker stats.
    @Test func aPaneCommitAsksForAFenceOnlyInTheMeasuredArm() {
        let arm = ["CMUX_CEF_RESIZE_FENCE": "1"]
        let measured = Rig(withPage: true, joinsFences: CEFLayerHosting.resizeFenceOn(in: arm), makesPorts: false)
        defer { measured.window.close() }
        #expect(measured.hosting.joinsResizeFence, "SETUP: the measured arm's page cannot join a fence")
        measured.hosting.paneCommitWillResize(measured.hosting.joinsResizeFence)
        _ = measured.step(0)
        #expect(measured.asks >= 1, "the measured arm's pane commit asked for no fence: the rig cannot see one")
    }
}
