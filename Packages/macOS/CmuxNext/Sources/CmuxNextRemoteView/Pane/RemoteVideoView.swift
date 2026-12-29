package import AppKit
import CmuxNextDesign

/// Hosts the presenter's layer at the image rect (1:1 device pixels, padded
/// or clipped, never scaled; `RemoteViewGeometry`) and the remote cursor
/// overlay (`RemoteCursorPresentation`: where the remote cursor differs from
/// the local pointer). Flipped, like stream pixels.
package final class RemoteVideoView: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let framePixels: CGSize
        let picturePixels: CGSize
        let backingScale: CGFloat
        let scaling: RemoteViewGeometry.Scaling
        let presenterID: ObjectIdentifier?
    }

    private struct CursorKey: Equatable {
        let visible: Bool
        let frame: CGRect
        let imageID: ObjectIdentifier?
    }

    private(set) var presenter: (any RemoteFramePresenter)?
    package private(set) var framePixels: CGSize = .zero
    private let cursorLayer = CALayer()
    private var cursor: RemoteCursorState?
    /// Whether the overlay draws the remote cursor (the pane's presentation decision).
    private(set) var drawsCursorOverlay = false
    private var appliedLayoutKey: LayoutKey?
    private var appliedCursorKey: CursorKey?
    private var appliedBackgroundColor: ColorKey?
    var layoutApplyCount = 0
    var cursorApplyCount = 0
    var backgroundApplyCount = 0

    /// How the frame maps onto the pane (`.fit` for compatibility sources).
    package var scaling: RemoteViewGeometry.Scaling = .native {
        didSet {
            guard scaling != oldValue else { return }
            applyScaling()
            needsLayout = true
        }
    }

    nonisolated package override var isFlipped: Bool { true }

    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        cursorLayer.actions = RemoteLayerActions.none
        cursorLayer.contentsGravity = .resize
        cursorLayer.magnificationFilter = .linear
        cursorLayer.minificationFilter = .trilinear
        cursorLayer.isHidden = true
        cursorLayer.zPosition = 1
        // The shadow the window server draws under every macOS cursor (HIServices cursors/*/info.plist:
        // black at 0.45, blur 2, 1 pt down), in this view's points, as on a worn remote shape.
        // Cursor images carry none. Flipped: positive y falls below. The color is the theme's opaque
        // shadow token (near black in every theme; the app theme, as RemotePaneColors' defaults), not a raw gray.
        cursorLayer.shadowColor = ThemeTokens.unresolved.shadow.cgColor
        cursorLayer.shadowOpacity = 0.45
        cursorLayer.shadowRadius = 1
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        layer?.addSublayer(cursorLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    package func install(_ presenter: any RemoteFramePresenter) {
        self.presenter?.layer.removeFromSuperlayer()
        self.presenter = presenter
        appliedLayoutKey = nil
        layer?.insertSublayer(presenter.layer, at: 0)
        presenter.setBackingScale(backingScale)
        applyScaling()
        needsLayout = true
    }

    /// A fitted image fills its layer (filtered); a native one is 1:1. A decoded picture that
    /// lands one pixel per device pixel on the image rect is drawn unfiltered (nearest). Runs
    /// again when the picture's size, the frame size, the bounds or the backing scale change.
    private func applyScaling() {
        guard let layer = presenter?.layer else { return }
        let oneToOne = geometry?.showsOneToOne(picturePixels: shownPicturePixels) ?? false
        let gravity: CALayerContentsGravity = scaling == .fit ? .resize : .topLeft
        let minification: CALayerContentsFilter = oneToOne ? .nearest : (scaling == .fit ? .trilinear : .linear)
        let magnification: CALayerContentsFilter = oneToOne ? .nearest : .linear
        if layer.contentsGravity != gravity { layer.contentsGravity = gravity }
        if layer.minificationFilter != minification { layer.minificationFilter = minification }
        if layer.magnificationFilter != magnification { layer.magnificationFilter = magnification }
    }

    /// The pixel space of the image rect and the cursor overlay (a `cmux.rd/1` stream's size).
    package func setFramePixels(_ size: CGSize) {
        guard size != framePixels else { return }
        framePixels = size
        needsLayout = true
    }

    /// The decoded picture's own size, when it may differ from `framePixels` (a smaller picture
    /// under `video.scaled`). Zero: the picture is `framePixels` large.
    package private(set) var picturePixels: CGSize = .zero

    package func setPicturePixels(_ size: CGSize) {
        guard size != picturePixels else { return }
        picturePixels = size
        needsLayout = true
    }

    /// The picture's size for the filter choice.
    private var shownPicturePixels: CGSize {
        picturePixels.width >= 1 && picturePixels.height >= 1 ? picturePixels : framePixels
    }

    /// The remote cursor and whether the overlay draws it. Moves the layer at once (a
    /// cursor update must not wait for the next layout pass).
    func setRemoteCursor(_ cursor: RemoteCursorState?, drawsOverlay: Bool) {
        guard cursor != self.cursor || drawsOverlay != drawsCursorOverlay else { return }
        self.cursor = cursor
        drawsCursorOverlay = drawsOverlay
        placeCursor()
    }

    package func setBackground(_ color: NSColor) {
        let key = ColorKey(color)
        guard appliedBackgroundColor != key else { return }
        appliedBackgroundColor = key
        backgroundApplyCount += 1
        layer?.backgroundColor = color.cgColor
    }

    package var backingScale: CGFloat { window?.backingScaleFactor ?? WindowlessScale.current ?? 2 }

    var geometry: RemoteViewGeometry? {
        guard framePixels.width > 0, framePixels.height > 0 else { return nil }
        return RemoteViewGeometry(framePixels: framePixels, bounds: bounds, backingScale: backingScale, scaling: scaling)
    }

    package override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        presenter?.setBackingScale(backingScale)
        if cursorLayer.contentsScale != backingScale { cursorLayer.contentsScale = backingScale }
        needsLayout = true
    }

    package override func layout() {
        super.layout()
        let key = LayoutKey(
            bounds: bounds,
            framePixels: framePixels,
            picturePixels: picturePixels,
            backingScale: backingScale,
            scaling: scaling,
            presenterID: presenter.map { ObjectIdentifier($0) }
        )
        if appliedLayoutKey != key {
            appliedLayoutKey = key
            layoutApplyCount += 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let layer = presenter?.layer {
                if let geometry {
                    if layer.frame != geometry.imageRect { layer.frame = geometry.imageRect }
                    if layer.isHidden { layer.isHidden = false }
                } else if !layer.isHidden {
                    layer.isHidden = true
                }
            }
            // Bounds, frame or picture size changed (every one of them asks for a layout).
            applyScaling()
            CATransaction.commit()
        }
        placeCursor()
    }

    /// The overlay at the remote position, in the remote shape at the picture's scale
    /// (the system arrow until a shape arrived).
    private func placeCursor() {
        guard drawsCursorOverlay, let geometry, let cursor, cursor.visible,
              geometry.containsStreamPixel(cursor.position.x, cursor.position.y) else {
            let hiddenKey = CursorKey(visible: false, frame: .zero, imageID: nil)
            guard appliedCursorKey != hiddenKey else { return }
            appliedCursorKey = hiddenKey
            cursorApplyCount += 1
            if !cursorLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursorLayer.isHidden = true
                CATransaction.commit()
            }
            return
        }
        let point = geometry.panePoint(forStreamPixel: cursor.position.x, cursor.position.y)
        let frame: CGRect
        let image: AnyObject
        if let shape = cursor.shape {
            let scale = geometry.pointsPerStreamPixel
            image = shape.image
            frame = CGRect(x: point.x - shape.hotSpot.x * scale, y: point.y - shape.hotSpot.y * scale,
                           width: shape.pixelSize.width * scale, height: shape.pixelSize.height * scale)
        } else {
            let arrow = NSCursor.arrow
            image = arrow.image
            frame = CGRect(origin: CGPoint(x: point.x - arrow.hotSpot.x, y: point.y - arrow.hotSpot.y), size: arrow.image.size)
        }
        let key = CursorKey(visible: true, frame: frame, imageID: ObjectIdentifier(image))
        guard appliedCursorKey != key else { return }
        appliedCursorKey = key
        cursorApplyCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if cursorLayer.contents as AnyObject? !== image { cursorLayer.contents = image }
        if cursorLayer.frame != frame { cursorLayer.frame = frame }
        if cursorLayer.isHidden { cursorLayer.isHidden = false }
    }
}
