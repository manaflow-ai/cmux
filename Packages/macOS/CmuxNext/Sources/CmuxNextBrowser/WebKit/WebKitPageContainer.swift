import AppKit
import CmuxNextDesign

/// A WebKit tab's `contentView`: the parent of the `WKWebView`, owned by
/// the tab. The chrome pins this container with Auto Layout; the web view
/// inside uses only autoresizing.
///
/// WebKit's attached Web Inspector (WebInspectorUIProxyMac) adds its view to
/// the web view's superview and sets the web view's frame to the area left,
/// and applies that again whenever the web view's frame changes. It must be
/// the only owner of the web view's frame while attached: when the chrome
/// pinned the web view itself, every layout pass reset it to full size and
/// WebKit shrank it back, so the inspector flickered on every frame. This
/// container never sets the web view's frame after adding it while the
/// inspector is attached; a container resize reaches it once through
/// autoresizing, and WebKit re-places both. Device emulation places the web
/// view itself only while it is alone in the container.
final class WebKitPageContainer: NSView {
    private struct EmulationLayoutKey: Equatable {
        let frameSize: NSSize
        let emulation: BrowserEmulation?
        let pageAlone: Bool
        let pageID: ObjectIdentifier
    }

    /// The web view; WebKit owns its frame (an attached inspector shrinks it).
    private(set) weak var page: NSView?
    private var appliedEmulationKey: EmulationLayoutKey?
    var emulatedPlacementApplyCount = 0

    init(page: NSView) {
        self.page = page
        super.init(frame: .zero)
        page.frame = bounds
        page.autoresizingMask = [.width, .height]
        page.translatesAutoresizingMaskIntoConstraints = true
        addSubview(page)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { false }

    /// WebKit added or removed a view beside the page (the attached Web
    /// Inspector shows and hides this way).
    var onSubviewsChange: (() -> Void)?

    /// Its pane started a key resize (`WebKitPageContainer+PaneMotion`): the tab reads the page's color for the gap.
    var onPaneMotion: (() -> Void)?

    /// The appearance the page draws in changed (a theme, or macOS light/dark): the tab reads the page's color again,
    /// since a page that follows `prefers-color-scheme` changes its own background with it.
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        appliedEmulationKey = nil
        onSubviewsChange?()
        if emulation != nil { needsLayout = true }
    }

    override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        appliedEmulationKey = nil
        onSubviewsChange?()
        if emulation != nil { needsLayout = true }
    }

    // MARK: Device emulation (WebKitTab+DeviceEmulation)

    /// The tab's emulation, nil for none. For a device the web view gets
    /// exactly the device's CSS size, centered at the top, and the container
    /// scales its bounds when the device is bigger than the pane (Chrome's
    /// fit), so the page's viewport stays the device's. For a fit the web
    /// view gets the desktop layout size for the fit area and the container
    /// scales it to fill that area (centered when the pane is wider), with a
    /// `BrowserFitFrameView` around it (backdrop, bounds, bar). While an attached Web Inspector
    /// shares the container, WebKit owns the web view's frame: the container
    /// then keeps unscaled bounds and autoresizing and leaves the frame alone
    /// (only the user agent and scale factor apply); when the inspector goes,
    /// the device size returns.
    var emulation: BrowserEmulation? {
        didSet {
            guard emulation != oldValue else { return }
            appliedEmulationKey = nil
            placeEmulatedPage()
        }
    }

    private var isEffectivelyHidden: Bool { isHiddenOrHasHiddenAncestor || isParkedOrHasParkedAncestor }

    override func layout() {
        if isEffectivelyHidden {
            if parkedFromSize == nil { parkedFromSize = bounds.size }
            super.layout()
            return
        }
        catchUpParkedResize()
        super.layout()
        placeEmulatedPage()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if isEffectivelyHidden {
            if parkedFromSize == nil { parkedFromSize = bounds.size }
            return
        }
        if emulation != nil { placeEmulatedPage() }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        // A hidden or parked page does no view work while invisible (O(visible) on window resize); the web view
        // (and an attached inspector) take the container's size once when revealed.
        if isEffectivelyHidden {
            if parkedFromSize == nil { parkedFromSize = oldSize }
            return
        }
        guard emulation != nil, pageAlone else { return super.resizeSubviews(withOldSize: oldSize) }
        placeEmulatedPage()
    }

    /// The container's size when a resize first reached it while hidden or parked; nil when its subviews have its size.
    private var parkedFromSize: NSSize?

    /// Shown again: the one resize it left alone while hidden or parked runs now, in the same turn as the show.
    override var isHidden: Bool {
        didSet { if !isEffectivelyHidden { catchUpParkedResize() } }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        catchUpParkedResize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !isEffectivelyHidden { catchUpParkedResize() }
    }

    /// The resize left alone while hidden or parked: a page alone in the container takes the container's bounds;
    /// with an attached inspector or an emulation the container resizes its subviews from the pre-park size.
    fileprivate func catchUpParkedResize() {
        guard !isEffectivelyHidden, let size = parkedFromSize else { return }
        parkedFromSize = nil
        if emulation == nil, pageAlone, let page {
            if page.frame != bounds { page.frame = bounds }
        } else {
            resizeSubviews(withOldSize: size)
        }
    }

    fileprivate func preparePageForReveal(targetRect: CGRect) {
        guard targetRect.width >= 1, targetRect.height >= 1 else { return }
        let savedOldSize = parkedFromSize ?? bounds.size
        if frame != targetRect { frame = targetRect }
        if !pageAlone {
            if isEffectivelyHidden {
                parkedFromSize = savedOldSize
            } else {
                parkedFromSize = nil
                super.resizeSubviews(withOldSize: savedOldSize)
            }
        } else if emulation == nil, let page {
            parkedFromSize = nil
            if page.frame != bounds { page.frame = bounds }
        } else {
            parkedFromSize = nil
            placeEmulatedPage()
        }
    }

    private var isScaledForEmulation = false
    /// A fit's backdrop, bounds hairline and bar (below the page), nil otherwise.
    private var fitFrame: BrowserFitFrameView?

    /// The web view is alone in the container (no attached Web Inspector beside it).
    private var pageAlone: Bool { subviews.allSatisfy { $0 === page || $0 === fitFrame } }

    private func placeEmulatedPage() {
        guard let page else { return }
        let alone = pageAlone
        let key = EmulationLayoutKey(frameSize: frame.size, emulation: emulation, pageAlone: alone, pageID: ObjectIdentifier(page))
        guard appliedEmulationKey != key else { return }
        appliedEmulationKey = key
        emulatedPlacementApplyCount += 1

        updateFitFrame()
        if let fitFrame, fitFrame.isHidden != !alone { fitFrame.isHidden = !alone }
        guard let placement = emulatedPlacement(), alone else {
            // No emulation, or the inspector owns the web view's frame.
            guard isScaledForEmulation else { return }
            isScaledForEmulation = false
            setBoundsSize(frame.size)
            setBoundsOrigin(.zero)
            page.autoresizingMask = [.width, .height]
            if alone { page.frame = bounds }
            return
        }
        isScaledForEmulation = true
        let (target, scale) = placement
        let scaled = CGSize(width: frame.width / scale, height: frame.height / scale)
        if bounds.size != scaled { setBoundsSize(scaled) }
        if bounds.origin != .zero { setBoundsOrigin(.zero) }
        page.autoresizingMask = []
        if page.frame != target { page.frame = target }
        if let fitFrame {
            // Drawn at 1:1 points whatever the container's scale.
            let whole = CGRect(origin: .zero, size: scaled)
            if fitFrame.frame != whole { fitFrame.frame = whole }
            if fitFrame.bounds.size != frame.size { fitFrame.setBoundsSize(frame.size) }
            let presented = CGRect(x: target.minX * scale, y: target.minY * scale, width: target.width * scale, height: target.height * scale)
            fitFrame.update(emulation: emulation, presented: presented, layout: target.size, scale: scale)
        }
    }

    /// Adds the fit frame for a fit (below the page) and removes it otherwise.
    private func updateFitFrame() {
        if emulation?.fit != nil, fitFrame == nil {
            let view = BrowserFitFrameView()
            fitFrame = view
            addSubview(view, positioned: .below, relativeTo: page)
        } else if emulation?.fit == nil, let view = fitFrame {
            fitFrame = nil
            view.removeFromSuperview()
        }
    }

    /// The web view's frame (in the container's scaled bounds) and the
    /// container's scale for the emulation in the current frame, nil to show
    /// the page as is. A device sits centered at the top; a fit sits where
    /// `BrowserEmulation.presentedRect` puts it, inside the fit frame's margins.
    private func emulatedPlacement() -> (CGRect, CGFloat)? {
        guard let emulation, frame.width > 0, frame.height > 0 else { return nil }
        let whole = CGRect(origin: .zero, size: frame.size)
        if emulation.fit != nil {
            guard let viewport = emulation.viewport(in: emulation.layoutArea(in: whole).size),
                  let presented = emulation.presentedRect(in: whole) else { return nil }
            let scale = viewport.scale
            return (CGRect(x: presented.minX / scale, y: presented.minY / scale, width: viewport.size.width, height: viewport.size.height), scale)
        }
        guard emulation.width > 0, emulation.height > 0 else { return nil }
        let size = CGSize(width: emulation.width, height: emulation.height)
        let scale = min(1, frame.width / size.width, frame.height / size.height)
        let scaled = CGSize(width: frame.width / scale, height: frame.height / scale)
        // Not flipped: the top edge is maxY.
        return (CGRect(x: ((scaled.width - size.width) / 2).rounded(.down), y: scaled.height - size.height, width: size.width, height: size.height), scale)
    }
}

extension WebKitPageContainer: ParkingObserver, RevealPreparable {
    func parkingDidChange() {
        if !isHiddenOrHasHiddenAncestor, !isParkedOrHasParkedAncestor { catchUpParkedResize() }
    }

    func prepareForReveal(targetRect: CGRect, scale: CGFloat) {
        preparePageForReveal(targetRect: targetRect)
    }
}
