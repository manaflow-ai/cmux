public import AppKit

/// The window's content host as the curved main pane (cx-rkgu): a rounded
/// clip around the workspace content. Corners are circular (not
/// continuous) so the Chromium page mask, built from this layer's radius
/// (`CEFClipShape.clips(around:)`), matches them exactly, as for
/// `PaneClipView`. `masksToBounds` clips terminals (IOSurface and Metal
/// layers) and web views; Chromium pages are child windows and clip
/// through that mask.
public final class MainPaneCardView: NSView {
    /// Called after the frame moves or resizes (the sidebar's animation
    /// moves it every frame), so the chrome shade follows in the same pass.
    public var onFrameChange: (() -> Void)?

    /// Called when `masksToBounds` changes so Chromium child-window pages
    /// re-read their clip shape.
    public var onClipChange: (() -> Void)?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .circular
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    override public func setFrameOrigin(_ newOrigin: NSPoint) {
        let changed = frame.origin != newOrigin
        super.setFrameOrigin(newOrigin)
        if changed { onFrameChange?() }
    }

    override public func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { onFrameChange?() }
    }

    /// Places the workspaces a window shows side by side in these bounds (`WindowController.arrangeOnScreen`, Debug
    /// Settings `sidebar.multiView`), now and after every resize; nil while one workspace fills the host by its
    /// autoresizing mask.
    public var arrangeContent: ((CGRect) -> Void)? {
        didSet { arrangeContent?(bounds) }
    }

    override public func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        arrangeContent?(bounds)
    }

    /// Whether the card clips its content: when rounded. That clip is what Chromium pages
    /// (`CEFClipShape.clips(around:)`) and the window overlay's rings (`OverlayPlane.roundedClip`) read for
    /// the card's edge.
    private var clips: Bool { clipsSlidingDock || (layer?.cornerRadius ?? 0) > 0 }

    /// Keep a sliding Dock inside the content area even when the card has square corners.
    public var clipsSlidingDock = false {
        didSet { if clipsSlidingDock != oldValue { applyClip() } }
    }

    /// Applies `clips`; returns whether it changed. A clip that comes or goes moves no page, so
    /// Chromium pages are told to re-read their clip shape.
    @discardableResult
    private func applyClip() -> Bool {
        guard let layer, layer.masksToBounds != clips else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.masksToBounds = clips
        CATransaction.commit()
        onClipChange?()
        return true
    }

    /// Returns whether the radius or the clip changed. Square (0) does not clip at rest, so the
    /// flat pane behaves exactly as before the curved one existed.
    @discardableResult
    public func setCornerRadius(_ radius: CGFloat) -> Bool {
        guard let layer else { return false }
        let radiusChanged = layer.cornerRadius != radius
        let targetClips = clipsSlidingDock || radius > 0
        let clipChanged = layer.masksToBounds != targetClips
        guard radiusChanged || clipChanged else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if radiusChanged { layer.cornerRadius = radius }
        if clipChanged { layer.masksToBounds = targetClips }
        CATransaction.commit()
        if clipChanged { onClipChange?() }
        return true
    }
}
