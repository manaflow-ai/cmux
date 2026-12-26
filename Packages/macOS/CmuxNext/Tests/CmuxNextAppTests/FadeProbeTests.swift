import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
@testable import CmuxNextLayout
import Testing

/// Probe, never merged: does the dim over an unfocused pane fade, in a window nobody ordered in and in one on screen?
@MainActor @Suite(.serialized, .closesItsWindows) struct FadeProbeTests {
    typealias Commit = PaneLayoutCommitTests

    static func dim(_ overlay: PaneOverlayView) -> CALayer? { overlay.layer?.sublayers?.first }

    @Test(arguments: [false, true]) func paneDim(onScreen: Bool) throws {
        try FadeInactivePanesTests.withSetting(true) {
            let harness = Commit.Harness(FadeInactivePanesTests.twoPanes(), focused: "p1", holds: false)
            defer { harness.window.closeAfterTest() }
            if onScreen { harness.window.orderFrontRegardless() }
            harness.root.syncWithModel()
            Commit.rest(harness)
            if onScreen {
                harness.root.layoutSubtreeIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            }
            let p1 = try FadeInactivePanesTests.overlay(harness, "p1"), p2 = try FadeInactivePanesTests.overlay(harness, "p2")
            print("PROBE fade onScreen=\(onScreen) screen=\(harness.window.screen != nil) visible=\(harness.window.occlusionState.contains(.visible)) duration=\(Motion.feedback.duration(.paneDim)) disabled=\(CATransaction.disableActions()) dims=\(p1.dimOpacity),\(p2.dimOpacity) layer=\(String(describing: Self.dim(p2)))")
            harness.model.focus("p2", notify: false)
            harness.root.syncWithModel()
            print("PROBE fade onScreen=\(onScreen) after focus fades=\(p1.dimFades),\(p2.dimFades) dims=\(p1.dimOpacity),\(p2.dimOpacity)")
            var shown: [String] = []
            let start = CACurrentMediaTime()
            for _ in 0..<12 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.015))
                let a = Self.dim(p1)?.presentation()?.opacity ?? -1, b = Self.dim(p2)?.presentation()?.opacity ?? -1
                shown.append(String(format: "%.0fms:%.2f/%.2f", (CACurrentMediaTime() - start) * 1000, a, b))
            }
            print("PROBE fade onScreen=\(onScreen) shown \(shown.joined(separator: " "))")
        }
    }

    /// A bare layer, for comparison: in a window or not, on screen or not, added in this turn or shown before.
    @Test(arguments: [false, true]) func bareLayer(onScreen: Bool) {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        view.wantsLayer = true
        window.contentView = view
        let layer = CALayer()
        layer.frame = view.bounds
        layer.backgroundColor = NSColor.red.cgColor
        view.layer?.addSublayer(layer)
        if onScreen { window.orderFrontRegardless() }
        Motion.feedback.transaction(.paneDim) { layer.opacity = 0.5 }
        let sameTurn = layer.animation(forKey: "opacity") != nil
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        Motion.feedback.transaction(.paneDim) { layer.opacity = 1 }
        print("PROBE bare onScreen=\(onScreen) sameTurn=\(sameTurn) later=\(layer.animation(forKey: "opacity") != nil)")
    }
}
