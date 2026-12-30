import AppKit
import CmuxNextDesign

/// The gesture belongs to this list. Its app owns the order and sends new children after a move.
final class AppSceneReorderableNSView: AppSceneStackNSView, NSGestureRecognizerDelegate {
    struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private weak var source: AppSceneNodeNSView?
    private let insertion = CALayer()
    private(set) var appliedInsertionColorKey: ColorKey?
    private lazy var pan = NSPanGestureRecognizer(target: self, action: #selector(reorder(_:)))

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        pan.delegate = self
        pan.delaysPrimaryMouseButtonEvents = true
        addGestureRecognizer(pan)
        insertion.isHidden = true
        insertion.zPosition = 1
        layer?.addSublayer(insertion)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let enabled = node.flag("onMove") && !node.flag("disabled")
        if pan.isEnabled != enabled { pan.isEnabled = enabled }
    }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown else { return true }
        let point = convert(event.locationInWindow, from: nil)
        source = childViews.first { $0.frame.contains(point) && $0.node.string("reorderKey") != nil && !$0.node.flag("disabled") }
        // Let inputs inside the row and an inner list handle their own drags.
        var hit = hitTest(superview?.convert(event.locationInWindow, from: nil) ?? point)
        while let view = hit, view !== self {
            if view is AppSceneReorderableNSView || view is NSSlider || view is NSTextView ||
                (view as? NSTextField)?.isEditable == true || (view as? AppSceneNodeNSView)?.node.flag("disabled") == true {
                source = nil
                break
            }
            hit = view.superview
        }
        return source != nil
    }

    /// The final index excludes the dragged child. A drop outside the list or in the same slot does nothing.
    func placement(of source: AppSceneNodeNSView, at point: CGPoint) -> (index: Int, edge: CGFloat)? {
        guard bounds.contains(point) else { return nil }
        var containsSource = false
        var otherCount = 0
        var targetIndex: Int?
        var targetMinY: CGFloat = 0
        var lastOtherMaxY: CGFloat = 0
        for child in childViews {
            if child === source {
                containsSource = true
                continue
            }
            if targetIndex == nil, point.y < child.frame.midY {
                targetIndex = otherCount
                targetMinY = child.frame.minY
            }
            lastOtherMaxY = child.frame.maxY
            otherCount += 1
        }
        guard containsSource else { return nil }
        let index = targetIndex ?? otherCount
        guard childViews[index] !== source else { return nil }
        return (index, targetIndex != nil ? targetMinY : lastOtherMaxY)
    }

    @objc private func reorder(_ sender: NSPanGestureRecognizer) {
        let place = source.flatMap { placement(of: $0, at: sender.location(in: self)) }
        switch sender.state {
        case .began, .changed:
            guard let place else {
                if !insertion.isHidden {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    insertion.isHidden = true
                    CATransaction.commit()
                }
                return
            }
            let nextFrame = CGRect(x: 0, y: max(0, min(bounds.height - 1, place.edge)), width: bounds.width, height: 1)
            let inkColor = performWithTheme { Palette.textPrimary }
            let colorKey = ColorKey(inkColor, in: effectiveAppearance)
            let needsColor = colorKey == nil || appliedInsertionColorKey != colorKey
            let needsFrame = insertion.frame != nextFrame
            let needsShow = insertion.isHidden
            guard needsColor || needsFrame || needsShow else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsColor {
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    insertion.backgroundColor = inkColor.cgColor // the theme's ink, not the system accent
                }
                appliedInsertionColorKey = colorKey
            }
            if needsFrame { insertion.frame = nextFrame }
            if needsShow { insertion.isHidden = false }
            CATransaction.commit()
        case .ended:
            if !insertion.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                insertion.isHidden = true
                CATransaction.commit()
            }
            if let place, let key = source?.node.string("reorderKey") {
                send("move", ["id": .string(key), "index": .number(Double(place.index))])
            }
            source = nil
        default:
            if !insertion.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                insertion.isHidden = true
                CATransaction.commit()
            }
            source = nil
        }
    }
}
