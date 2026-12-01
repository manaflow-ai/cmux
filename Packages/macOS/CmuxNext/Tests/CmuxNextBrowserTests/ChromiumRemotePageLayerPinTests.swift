import AppKit
@testable import CmuxNextBrowser
import QuartzCore
import Testing

/// A remote Cocoa page's drawing stays at its pane's top in each live resize step.
///
/// The boundary: Chromium's remote_cocoa bridge, which runs in this process, shows the page through its
/// `RenderWidgetHostViewCocoa`. That view hosts its own layer (`setLayer:` then `setWantsLayer:`), and
/// `ui::DisplayCALayerTree` hangs the compositor's `CALayerHost` from the top left of a geometry-flipped sublayer
/// of it (display_ca_layer_tree.mm). The fork sizes that sublayer once, when the page leaves the Views widget
/// (`RenderWidgetHostNSViewBridge::EnableDisplay`: the view's bounds with autoresizing, then `kCALayerNotSizable`
/// for a marked page), and nothing sizes it again in a live resize. The render view and its backing layer took
/// each step's size while that sublayer kept an old one, so in the unflipped backing layer the page hung from its
/// old top: the measured offset against the `CALayerHost`'s place below the pane's top was slope 0.977, r 0.994,
/// median residual 1.0 pt over 53 frames (approaches/remote-cocoa rc-diag-1). Each case below is a layer state that
/// run logged. The views and the layers are stand-ins built as Chromium 157 builds them; the page view is the app's
/// own.
@MainActor @Suite
struct ChromiumRemotePageLayerPinTests {
    /// A step: the pane before and after, and the flipped sublayer's state before it (as rc-diag-1 logged it).
    struct Step: CustomTestStringConvertible, Sendable {
        let from: NSSize, to: NSSize
        /// The flipped sublayer's size before the step (stale, or off by autoresizing's rounding).
        let layer: NSSize
        /// Its autoresizing mask raw value: 0 after the fork's one fit, 18 (width and height sizable) without it.
        let mask: UInt32
        let note: String
        var testDescription: String { note }
    }

    /// Not main-actor state: `@Test(arguments:)` reads it outside the suite's actor.
    nonisolated static let steps: [Step] = [
        Step(from: NSSize(width: 355.5, height: 245), to: NSSize(width: 355.5, height: 387.5),
             layer: NSSize(width: 355.5, height: 245), mask: 0, note: "the pane grows, the layer was fit once"),
        Step(from: NSSize(width: 355.5, height: 245), to: NSSize(width: 354, height: 211),
             layer: NSSize(width: 355, height: 244.5), mask: 0, note: "the pane shrinks past a layer fit earlier"),
        Step(from: NSSize(width: 346, height: 205.5), to: NSSize(width: 354.5, height: 336.5),
             layer: NSSize(width: 362, height: 220), mask: 18, note: "autoresizing kept 16 x 14.5 pt of rounding"),
        Step(from: NSSize(width: 480, height: 300), to: NSSize(width: 360, height: 300),
             layer: NSSize(width: 480, height: 300), mask: 0, note: "a width change only"),
    ]

    /// Stands in for Chromium's `RenderWidgetHostViewCocoa`: the page view finds it by its class name.
    final class FakeRenderWidgetHostViewCocoa: NSView {}

    /// A pane holding a remote page as the bridges build it, at rest at `step.from`, its flipped layer as logged.
    static func page(_ step: Step) -> (pane: NSView, view: ChromiumHostPageView, render: NSView, flipped: CALayer, host: CALayer) {
        let pane = NSView(frame: NSRect(origin: .zero, size: step.from))
        let view = ChromiumHostPageView(frame: pane.bounds)
        pane.addSubview(view)
        view.remoteCocoa = true
        // cmux_rc_client_adopt_page: the WebContentsViewCocoa fills the container and resizes with it.
        let contents = NSView(frame: view.remoteContainer.bounds)
        contents.autoresizingMask = [.width, .height]
        view.remoteContainer.addSubview(contents)
        // RenderWidgetHostNSViewBridge::SetParentWebContentsNSView: the render view fills it and resizes with it,
        // and it hosts its own layer.
        let render = FakeRenderWidgetHostViewCocoa(frame: contents.bounds)
        render.autoresizingMask = [.width, .height]
        let background = CALayer()
        render.layer = background
        render.wantsLayer = true
        contents.addSubview(render)
        // ui::DisplayCALayerTree: the geometry-flipped layer and the compositor's CALayerHost at its top left.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let flipped = CALayer()
        flipped.isGeometryFlipped = true
        flipped.anchorPoint = .zero
        flipped.frame = CGRect(origin: .zero, size: step.layer)
        flipped.autoresizingMask = CAAutoresizingMask(rawValue: step.mask)
        let host = CALayer()
        host.anchorPoint = .zero
        host.position = .zero
        host.autoresizingMask = [.layerMaxXMargin, .layerMaxYMargin]
        flipped.addSublayer(host)
        background.addSublayer(flipped)
        CATransaction.commit()
        return (pane, view, render, flipped, host)
    }

    @Test(arguments: steps)
    func thePagesDrawingStaysAtItsPanesTop(step: Step) {
        let (pane, view, render, flipped, host) = Self.page(step)
        // One live resize step: the pane takes its new size, and its views follow by autoresizing.
        pane.setFrameSize(step.to)
        #expect(Self.follows(view.frame.size, step.to, in: pane))
        #expect(Self.follows(render.bounds.size, step.to, in: pane))
        // The CALayerHost hangs from the flipped layer's top left. In the render view's unflipped layer that top is the
        // flipped layer's maxY, and the render view fills the pane: its top is the pane's top when the two match.
        let below = render.bounds.height - flipped.frame.maxY
        #expect(below == 0, "the page's drawing hangs \(below) pt below its pane's top")
        #expect(flipped.frame == CGRect(origin: .zero, size: render.bounds.size))
        #expect(host.frame.origin == .zero)
        // Fit exactly, not resized from its old size: no autoresizing to carry rounding into the next step.
        #expect(flipped.autoresizingMask == [])
    }

    /// A step that changes nothing leaves the layers alone.
    @Test func aStepWithTheSameSizeChangesNothing() {
        let step = Self.steps[0]
        let (pane, _, render, flipped, _) = Self.page(step)
        pane.setFrameSize(step.to)
        let fitted = flipped.frame
        pane.setFrameSize(step.to)
        #expect(flipped.frame == fitted)
        #expect(flipped.frame.size == render.bounds.size)
    }

    /// A view that follows the pane by autoresizing has the pane's size to within one device pixel: autoresizing puts
    /// frames on the backing's pixels, so half points survive on a 2x display and are checked exactly there, and on a
    /// fleet worker's 1x display 355.5 became 355 (2026-12-01, layer-pin green 00c768d1). The pin itself is checked
    /// against the render view's own size, whatever the alignment.
    static func follows(_ size: NSSize, _ pane: NSSize, in view: NSView) -> Bool {
        let pixel = 1 / max(1, view.convertToBacking(NSSize(width: 1, height: 1)).width)
        return abs(size.width - pane.width) < pixel && abs(size.height - pane.height) < pixel
    }
}
