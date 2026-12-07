import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// Regression tests for interruptible animations: `Motion.presentationValue` before the first render-server commit,
/// proportional fade retargeting, rapid `Cmd+Shift+Enter` zoom/unzoom spam (mid-fade and multi-toggle pre-commit
/// bursts), `PaneCommitMotion` zPosition/chrome fallback cleanup on interruption, and `StripScrollbarView` reversal.
@MainActor
@Suite(.closesItsWindows) struct AnimationInterruptibilityTests {
    typealias Commit = PaneLayoutCommitTests
    typealias Zoom = PaneZoomMotionTests
    typealias Dim = PaneZoomDimTests

    static let dt = PaneMotionBench.frameBudget

    @Test func presentationValueReadsActiveUncommittedAnimationInsteadOfModelToValue() throws {
        let layer = CALayer()
        layer.opacity = 0
        try #require(layer.presentation() == nil, "SETUP: detached layer unexpectedly has a presentation tree")
        let full = Motion.panes.duration(.paneDim)
        try #require(full > 0, "SETUP: paneDim fade duration must be positive")

        // Uncommitted fade-in sets model opacity to 0.35 while the animation starts at 0.
        Motion.panes.set(layer, "opacity", to: Float(0.35), fade: .paneDim, from: Float(0))
        #expect(layer.opacity == Float(0.35))
        let sampled = (Motion.presentationValue(layer, "opacity") as? NSNumber)?.floatValue
        #expect(sampled == Float(0), "interrupted pre-commit fade-in must read fromValue 0, not model 0.35 (got \(String(describing: sampled)))")

        // Scheduled future fade holds fromValue until beginTime.
        layer.removeAllAnimations()
        let future = Motion.panes.scheduledFade(.paneDim, "opacity", from: Float(0.2), to: Float(0.8), after: 5, on: layer)
        layer.opacity = 0.8
        layer.add(future, forKey: "opacity")
        let futureSample = (Motion.presentationValue(layer, "opacity") as? NSNumber)?.floatValue
        #expect(futureSample == Float(0.2), "future scheduled fade should read fromValue 0.2, got \(String(describing: futureSample))")

        // Held value wins over model value when presentation() is nil.
        layer.removeAllAnimations()
        layer.opacity = 1
        layer.add(Motion.hold("opacity", at: Float(0)), forKey: "opacity")
        let heldSample = (Motion.presentationValue(layer, "opacity") as? NSNumber)?.floatValue
        #expect(heldSample == Float(0), "Motion.hold should report held value 0, got \(String(describing: heldSample))")

        // Finished forward-filled animation with explicit past beginTime reports toValue.
        layer.removeAllAnimations()
        let past = CABasicAnimation(keyPath: "opacity")
        past.fromValue = Float(0)
        past.toValue = Float(0.6)
        past.duration = 0.1
        past.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - 1
        past.fillMode = .forwards
        past.isRemovedOnCompletion = false
        layer.opacity = 0
        layer.add(past, forKey: "opacity")
        let pastSample = (Motion.presentationValue(layer, "opacity") as? NSNumber)?.floatValue
        #expect(pastSample == Float(0.6), "finished forward-filled animation should read toValue 0.6, got \(String(describing: pastSample))")
    }

    @Test func setProportionalPreservesFullDurationAndScalesPartialReversals() throws {
        let layer = CALayer()
        let full = Motion.panes.duration(.paneDim)
        try #require(full > 0, "SETUP: paneDim fade duration must be positive")

        let whole = MotionPresentation.setProportional(Motion.panes, layer, "opacity", to: Float(0), fade: .paneDim, fullSpan: Float(0.35), from: Float(0.35))
        #expect(whole.duration == full)
        #expect((whole.animation as? CABasicAnimation)?.duration == full)

        let half = MotionPresentation.setProportional(Motion.panes, layer, "opacity", to: Float(0), fade: .paneDim, fullSpan: Float(0.4), from: Float(0.2))
        #expect(abs(half.duration - full * 0.5) < 1e-4)
        #expect(abs(((half.animation as? CABasicAnimation)?.duration ?? 0) - full * 0.5) < 1e-4)

        let zero = MotionPresentation.setProportional(Motion.panes, layer, "opacity", to: Float(0), fade: .paneDim, fullSpan: Float(0.35), from: Float(0))
        #expect(zero.duration == 0)
        let zeroAnim = try #require(zero.animation as? CABasicAnimation)
        #expect(zeroAnim.duration > 0 && zeroAnim.duration < 0.01)
        #expect((zeroAnim.toValue as? Float) == 0)
    }

    @Test func unzoomMidZoomFadeContinuesFromIntermediateOpacityWithProportionalDuration() throws {
        let fullFade = try Dim.fade()
        let zoom = try PaneCommitMotionTests.zooming(frames: 2)
        defer { zoom.harness.window.closeAfterTest() }
        let harness = zoom.harness, screen = zoom.screen
        let comingDim = try #require(Dim.dim(harness))
        let fullOpacity = comingDim.layer.opacity
        try #require(fullOpacity > 0.05 && PaneCommitMotionTests.inFlight(screen))

        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let goingDim = try #require(Dim.dim(harness))
        #expect(goingDim.view === comingDim.view, "interrupting zoom mid-fade must reuse the existing dim view")
        let fadeOut = try #require(goingDim.layer.animation(forKey: "opacity") as? CABasicAnimation)
        let start = try #require((fadeOut.fromValue as? NSNumber)?.floatValue)
        #expect(start < fullOpacity - 0.01, "mid-zoom reversal jumped to full dim strength \(start) vs \(fullOpacity)")
        #expect(fadeOut.duration < fullFade, "mid-zoom reversal did not scale duration proportionally (\(fadeOut.duration) vs \(fullFade))")
        #expect((fadeOut.toValue as? Float) == 0)

        for _ in 0..<Commit.frames { _ = harness.root.advanceFrame(Self.dt) }
        #expect(Dim.dim(harness) == nil && !harness.root.advanceFrame(Self.dt))
    }

    @Test func zoomMidUnzoomFadeContinuesFromIntermediateOpacityWithoutSnappingToZero() throws {
        let fullFade = try Dim.fade()
        let zoom = try PaneCommitMotionTests.zooming(frames: 0)
        defer { zoom.harness.window.closeAfterTest() }
        let harness = zoom.harness, screen = zoom.screen
        Commit.rest(harness)

        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        for _ in 0..<2 { _ = harness.root.advanceFrame(Self.dt) }
        let goingDim = try #require(Dim.dim(harness))

        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let comingDim = try #require(Dim.dim(harness))
        #expect(comingDim.view === goingDim.view, "re-zooming mid-unzoom fade must reuse the existing dim view")
        let fadeIn = try #require(comingDim.layer.animation(forKey: "opacity") as? CABasicAnimation)
        let start = try #require((fadeIn.fromValue as? NSNumber)?.floatValue)
        let target = comingDim.layer.opacity
        #expect(start > 0.01 && start <= target, "re-zooming mid-unzoom snapped opacity to \(start) instead of continuing inside (0, \(target)]")
        #expect(fadeIn.duration < fullFade, "re-zooming mid-unzoom did not scale duration proportionally (\(fadeIn.duration) vs \(fullFade))")

        _ = PaneCommitMotionTests.toTheEnd(harness, screen)
        #expect(PaneCommitMotionTests.restsZoomed(zoom))
    }

    @Test func preCommitRoundTripBurstKeepsActiveGoingDimAndZoomMotionAlive() throws {
        _ = try Dim.fade()
        // 1. Round-trip (zoom -> unzoom) before commit while an unzoom dim is fading out (`.going`).
        let harness = Commit.Harness(Zoom.screens(), focused: "p4", holds: false)
        defer { harness.window.closeAfterTest() }
        PaneCommitMotionTests.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        Commit.rest(harness)

        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        let goingDim = try #require(Dim.dim(harness))
        try #require(screen.zoomDim.phase == .going)

        // Rapid double-tap Cmd+Shift+Enter before the next display frame commits.
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        #expect(Dim.dim(harness)?.view === goingDim.view, "double-tap before commit snapped the fading unzoom dim away in the key turn")
        _ = harness.root.advanceFrame(Self.dt)
        #expect(Dim.dim(harness)?.view === goingDim.view, "round-trip commit snapped the fading unzoom dim away")
        #expect(screen.zoomDim.phase == .going)
        Commit.rest(harness)
        #expect(Dim.dim(harness) == nil)

        // 2. Round-trip (unzoom -> zoom) before commit while a zoom motion is in flight (`.zooming`).
        let zoom = try PaneCommitMotionTests.zooming(frames: 2)
        defer { zoom.harness.window.closeAfterTest() }
        let zoomDim = try #require(Dim.dim(zoom.harness))
        zoom.harness.model.apply(screens: Zoom.screens())
        zoom.harness.root.syncWithModel()
        zoom.harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        zoom.harness.root.syncWithModel()
        _ = zoom.harness.root.advanceFrame(Self.dt)
        #expect(PaneCommitMotionTests.inFlight(zoom.screen), "round-trip burst snapped an in-flight zoom motion dead")
        #expect(Dim.dim(zoom.harness)?.view === zoomDim.view, "round-trip burst removed an in-flight zoom dim")
        let hosts = PaneCommitMotionTests.hosts(of: zoom.screen)
        for covered in ["p1", "p2", "p3"] as [PaneID] {
            let host = try #require(hosts[covered], "covered pane \(covered) missing from screen subviews")
            #expect(!host.isHidden, "round-trip burst hid covered pane \(covered) behind the still-moving zoomed pane")
        }
        _ = PaneCommitMotionTests.toTheEnd(zoom.harness, zoom.screen)
        #expect(PaneCommitMotionTests.restsZoomed(zoom))
    }

    @Test func preCommitTripleToggleBurstPreservesNetZoomAndUnzoomTransitions() throws {
        _ = try Dim.fade()
        // Grid -> zoom -> unzoom -> zoom before surface commits still runs the zoom move and dim.
        let harness = Commit.Harness(Zoom.screens(), focused: "p4", holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        PaneCommitMotionTests.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let surface = try #require(harness.provider.surface("p4"))

        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        surface.report()
        _ = harness.root.advanceFrame(Self.dt)
        #expect(PaneCommitMotionTests.inFlight(screen), "3x zoom burst before commit dropped the net zoom motion")
        #expect(Dim.dim(harness) != nil, "3x zoom burst before commit dropped the net zoom dim")
        _ = PaneCommitMotionTests.toTheEnd(harness, screen)

        // Zoomed -> unzoom -> zoom -> unzoom before surface commits still shows the unzoom dim fade-out.
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        for pane in ["p1", "p2", "p3", "p4"] as [PaneID] { harness.provider.surface(pane)?.report() }
        _ = harness.root.advanceFrame(Self.dt)
        #expect(Dim.dim(harness) != nil, "3x unzoom burst before commit dropped the net unzoom dim")
        #expect(screen.zoomDim.phase == .going)
        for _ in 0..<Commit.frames { _ = harness.root.advanceFrame(Self.dt) }
        #expect(Dim.dim(harness) == nil && !harness.root.advanceFrame(Self.dt))
    }

    @Test func rapidRepeatedZoomSpamLeavesSingleDimRestoresZPositionAndSettlesCleanly() throws {
        _ = try Dim.fade()
        let unzoom = try PaneCommitMotionTests.unzooming(frames: 1)
        let harness = unzoom.zoom.harness, screen = unzoom.zoom.screen
        defer { harness.window.closeAfterTest() }

        // Interrupting an unzoom with a zoom must lower the unzoomed host's raised zPosition immediately.
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        #expect((unzoom.host.layer?.zPosition ?? 99) == 0, "re-zooming mid-unzoom left host zPosition raised")

        // Spam 10 rapid toggles spaced 1-2 frames apart.
        for step in 0..<10 {
            let zoomed = step % 2 == 1
            harness.model.apply(screens: zoomed ? Zoom.screens(zoomedOn: "p4") : Zoom.screens())
            harness.root.syncWithModel()
            let ticks = step % 3 == 0 ? 1 : 2
            for _ in 0..<ticks { _ = harness.root.advanceFrame(Self.dt) }
            let dims = harness.root.overlayPlane.subviews.filter { $0.identifier?.rawValue == "pane.zoom.dim" }
            #expect(dims.count <= 1, "toggle \(step) leaked \(dims.count) zoom dim views")
        }
        // Ends on step 9 (zoomed == true).
        _ = PaneCommitMotionTests.toTheEnd(harness, screen)
        for _ in 0..<Commit.frames { _ = harness.root.advanceFrame(Self.dt) }
        #expect(PaneCommitMotionTests.restsZoomed(unzoom.zoom))
        #expect(PaneCommitMotionTests.lastFrames(on: screen).isEmpty)
        #expect((unzoom.host.layer?.zPosition ?? 99) == 0)
        #expect(!harness.root.advanceFrame(Self.dt))
    }

    @Test func uncutChromeClearsFallbackEndOpacityStepOnCustomMask() throws {
        let unzoom = try PaneCommitMotionTests.unzooming(frames: 1)
        let harness = unzoom.zoom.harness, screen = unzoom.zoom.screen
        defer { harness.window.closeAfterTest() }
        let p1 = try #require(harness.root.context.hosts["p1"])
        let ring = try #require(p1.chrome.layer)
        let customMask = CALayer()
        ring.mask = customMask
        ring.opacity = 1
        let change = PaneCommitMotion.Change(host: unzoom.host, old: unzoom.whole, new: unzoom.host.frame)
        screen.zoomDim.motion.cutChrome([p1], by: change, .unzoom, duration: 0.2)
        #expect(ring.animation(forKey: PaneCommitMotion.endOpacityKey) != nil)
        screen.zoomDim.motion.uncutChrome()
        #expect(ring.animation(forKey: PaneCommitMotion.endOpacityKey) == nil, "uncutChrome must clear fallback endOpacityKey")
        #expect(ring.mask === customMask)
    }

    @Test func stripScrollbarReversalUsesPresentationInsteadOfHardcodedOne() throws {
        try #require(Motion.panes.duration(.fadeOut) > 0, "SETUP: fadeOut duration must be positive")
        let bar = StripScrollbarView(hideClock: ContinuousClock())
        let band = CGRect(x: 0, y: 0, width: 400, height: 14)
        bar.update(.init(mode: .always, band: band, offset: 0, contentWidth: 800, viewportWidth: 400, snaps: []), scrolled: true)
        bar.update(.init(mode: .off, band: band, offset: 0, contentWidth: 800, viewportWidth: 400, snaps: []), scrolled: false)
        let thumb = try #require(bar.layer?.sublayers?.first)
        let anim = try #require(thumb.animation(forKey: "opacity") as? CABasicAnimation)
        let from = try #require((anim.fromValue as? NSNumber)?.floatValue)
        #expect(from == 0, "pre-commit hide reversal should start from uncommitted opacity 0, not hardcoded 1 (got \(from))")
        #expect(thumb.opacity == 0)
    }
}
