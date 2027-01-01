public import AppKit

/// Where a prewarmed page waits before it is adopted (the New Tab spare's parking): in the
/// target window (WebKit renders only views in a window and not hidden), far outside the window
/// content, fully transparent, never hit by the mouse, and out of the accessibility tree.
/// Adopting the page reparents it into a pane.
///
/// Its alpha is only to keep the page out of sight, so it does not hide a Chromium page in it
/// (``PageWebView/setChromiumVisibility(_:)``): a Chromium page's child window ignores alpha, and the
/// page draws there until it painted at its parked size, so adopting it shows a page that already
/// painted. Hidden by its alpha, a parked Chromium spare never painted, and each Cmd-T waited for the
/// pane's 500 ms paint-hold limit. Once it drew, it reports hidden until it is adopted, a frame wait
/// or a picture asks it to draw, or it is resized (`PageWebView+AwayDrawing`, CMUX-571).
@MainActor
public final class PageOffscreenParking: NSView {
    /// The size of the pane content the page will fill (nil: the window content's), far
    /// outside the window content. A web view's tracking areas ignore alpha and hit testing:
    /// parked over the content, the page's cards hovered and set the cursor under the tab in
    /// front of it.
    public static func frame(in bounds: NSRect, size: NSSize?) -> NSRect {
        NSRect(origin: NSPoint(x: bounds.minX - 100_000, y: bounds.minY - 100_000), size: size ?? bounds.size)
    }

    /// What was done to the pages that wait here, since this view was made. Always counted (a release build too):
    /// tests and `debug.new_tab` read how many pages out of sight an action laid out, and how often it made Chromium
    /// show and hide one. A page laid out here costs main-thread time for pixels nobody sees.
    public struct Counts: Equatable, Sendable {
        /// Calls of ``PageOffscreenParking/fit(to:)``.
        public var fits = 0
        /// Fits that changed this view's size or a waiting page's frame: each one lays its pages out again.
        public var resizes = 0
        /// Pages whose frame a fit changed.
        public var pagesResized = 0
        /// Layout passes of a page view (``PageWebView/layout()``) while it waited here.
        public var pageLayouts = 0
        /// Times a Chromium page that waited here was told another visibility than the one it had (shown, then
        /// hidden again once it drew): each "shown" unhides its view and its child window.
        public var visibilityFlips = 0
        /// The hides among ``visibilityFlips``. A hide lets Chromium give the page's frame up, and past its cap of
        /// pages that hold one it destroys a compositor for it, in a later task of its message pump.
        public var hides = 0
        /// Layout passes of a browser toolbar that waited here with its page (a New Tab spare's address row).
        public var chromeLayouts = 0
        /// Main-thread milliseconds inside ``PageOffscreenParking/fit(to:)``.
        public var fitMilliseconds = 0.0
        /// Main-thread milliseconds inside the calls that told a Chromium page here another visibility.
        public var flipMilliseconds = 0.0

        public init() {}
    }

    /// The counts since this view was made.
    public private(set) var counts = Counts()
    private(set) var frameWriteCount = 0
    private(set) var layoutPassCount = 0

    package func notePageLayout() { counts.pageLayouts += 1 }

    /// A browser toolbar laid out: counted when it waits in a parking view (a walk up its superviews, per layout).
    public static func noteChromeLayout(of view: NSView) {
        var next = view.superview
        while let here = next {
            if let parking = here as? PageOffscreenParking { return parking.counts.chromeLayouts += 1 }
            next = here.superview
        }
    }

    package func noteVisibilityFlip(visible: Bool, since start: ContinuousClock.Instant) {
        counts.visibilityFlips += 1
        if !visible { counts.hides += 1 }
        counts.flipMilliseconds += Self.milliseconds(ContinuousClock.now - start)
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    }

    private static func hasDirtyLayout(in view: NSView) -> Bool {
        if view.needsLayout || view.needsUpdateConstraints { return true }
        for subview in view.subviews {
            if hasDirtyLayout(in: subview) { return true }
        }
        return false
    }

    /// Sizes the parking view and the page in it to `size` and lays them out now.
    public func fit(to size: NSSize) {
        guard let superview else { return }
        let start = ContinuousClock.now
        let target = Self.frame(in: superview.bounds, size: size)
        var resized = frame != target
        if resized {
            frame = target
            frameWriteCount += 1
        }
        for view in subviews where view.frame != bounds {
            view.frame = bounds
            counts.pagesResized += 1
            resized = true
        }
        if resized || Self.hasDirtyLayout(in: self) {
            layoutSubtreeIfNeeded()
            layoutPassCount += 1
        }
        counts.fits += 1
        if resized { counts.resizes += 1 }
        counts.fitMilliseconds += Self.milliseconds(ContinuousClock.now - start)
    }

    override public init(frame: NSRect) {
        super.init(frame: frame)
        alphaValue = 0
        setAccessibilityElement(false)
        setAccessibilityHidden(true)
    }

    public required init?(coder: NSCoder) { nil }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }
    override public var acceptsFirstResponder: Bool { false }
    override public func accessibilityChildren() -> [Any]? { [] }
}
