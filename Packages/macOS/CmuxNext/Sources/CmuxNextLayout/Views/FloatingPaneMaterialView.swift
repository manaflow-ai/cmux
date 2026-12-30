import AppKit
import CmuxNextDesign

/// The system material behind a floating pane's see-through background (Debug Settings > Floating Pane >
/// Material): it blurs the panes under the card. A look knob for DEV and NIGHTLY builds: the default is no
/// material, so the card makes this view only while the knob has one. It takes no clicks.
final class FloatingPaneMaterialView: NSView {
    private struct MaskKey: Hashable {
        let width: CGFloat
        let height: CGFloat
        let topLeft: CGFloat
        let topRight: CGFloat
        let bottomLeft: CGFloat
        let bottomRight: CGFloat

        init(size: CGSize, corners: FloatingPaneCorners) {
            width = size.width
            height = size.height
            topLeft = corners.topLeft
            topRight = corners.topRight
            bottomLeft = corners.bottomLeft
            bottomRight = corners.bottomRight
        }
    }

    private nonisolated static let maskFillColor = NSColor.black.cgColor
    private static let maxMaskCacheEntries = 8

    private let effect = NSVisualEffectView() // glass-level-allow: a debug look knob of the floating pane (FloatingPaneTunables.material), off by default, not a surface level
    internal var effectViewForTesting: NSVisualEffectView { effect }
    private var shown: (size: CGSize, corners: FloatingPaneCorners)?
    private var maskCache: [MaskKey: NSImage] = [:]
    internal private(set) var maskBuildCount = 0
    internal private(set) var maskApplyCount = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.autoresizingMask = [.width, .height]
        effect.frame = bounds
        addSubview(effect)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows `material` in the card's outline. The mask is made again only when the size or a corner changes (each
    /// frame of a resize while the knob has a material).
    func show(_ material: NSVisualEffectView.Material, corners: FloatingPaneCorners) {
        if effect.material != material { effect.material = material }
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let geometryChanged = shown?.size != size || shown?.corners != corners
        guard geometryChanged || effect.maskImage == nil else { return }
        shown = (size, corners)
        effect.maskImage = cachedMask(size: size, corners: corners)
        maskApplyCount += 1
    }

    private func cachedMask(size: CGSize, corners: FloatingPaneCorners) -> NSImage {
        let key = MaskKey(size: size, corners: corners)
        if let cached = maskCache[key] { return cached }
        maskBuildCount += 1
        let built = Self.mask(size: size, corners: corners)
        if maskCache.count >= Self.maxMaskCacheEntries { maskCache.removeAll(keepingCapacity: true) }
        maskCache[key] = built
        return built
    }

    /// The outline as a mask image. Not bound to the main actor: AppKit calls the drawing block when it draws
    /// the image, on the thread that draws.
    private nonisolated static func mask(size: CGSize, corners: FloatingPaneCorners) -> NSImage {
        NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Alpha-only coverage of the mask: this colour is never displayed.
            context.setFillColor(Self.maskFillColor)
            context.addPath(corners.path(in: rect))
            context.fillPath()
            return true
        }
    }
}
