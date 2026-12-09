import AppKit
import CmuxNextDesign
import QuartzCore

/// Layer-hosting view under the rows that draws the drag gap and the Pinned/Unpinned
/// boundary hairline as plain CALayers, animated with a CA spring. Group lines are views
/// that move with the rows (SidebarGroupLineViews, cx-ai79). The selection highlight is not
/// here: each selected row and item paints its own fill in place
/// (SIDEBAR-SELECTION-NO-TRAVEL-ANIMATION).
final class SidebarDecorationView: NSView {
    private let gap = CALayer()
    private let pinnedDivider = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Assigning the layer before wantsLayer makes this view layer-hosting,
        // so its sublayers are ours to manage.
        let root = CALayer()
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        gap.cornerCurve = .continuous
        gap.opacity = 0
        pinnedDivider.opacity = 0
        root.addSublayer(gap)
        root.addSublayer(pinnedDivider)
        // Flat gray gap and hairline divider: no rim, no shadow, no border.
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    private func updateColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        performWithTheme {
            gap.backgroundColor = Palette.hoverFill.cgColor
            pinnedDivider.backgroundColor = Palette.separator.cgColor
        }
        gap.cornerRadius = SidebarStyle.rowCornerRadius
        CATransaction.commit()
    }

    /// Moves decorative layers by `dy` at once, from where they show now, with the rows
    /// and the scroll offset (the sidebar keeping what the user sees after a
    /// close; close-focus.md): no visible change.
    func shift(by dy: CGFloat) {
        for layer in [gap, pinnedDivider] {
            let current = layer.presentation()?.frame ?? layer.frame
            layer.removeAnimation(forKey: "position")
            layer.removeAnimation(forKey: "bounds")
            Motion.sidebar.transaction(nil) { layer.frame = current.offsetBy(dx: 0, dy: dy) }
        }
    }

    /// Shows the drag gap placeholder (nil hides it): springs it to `frame`
    /// from its on-screen position (a new move mid-glide retargets without a
    /// jump) and fades it in or out.
    func setGap(_ frame: CGRect?, animated: Bool) {
        updateColors()
        animate(gap, to: frame, animated: animated)
    }

    /// Shows the hairline divider between the Pinned section (`sec_pinned`) and the unpinned
    /// workspace list below it (nil hides it), springing with the rows on layout and drag updates.
    func setPinnedDivider(_ frame: CGRect?, animated: Bool) {
        updateColors()
        animate(pinnedDivider, to: frame, animated: animated)
    }

    private func animate(_ layer: CALayer, to frame: CGRect?, animated: Bool) {
        let spring = MotionSpring.move
        let visible = frame != nil
        let shownOpacity = layer.animation(forKey: "opacity") != nil
            ? ((Motion.presentationValue(layer, "opacity") as? NSNumber)?.floatValue ?? layer.opacity)
            : layer.opacity
        let wasVisible = shownOpacity > 0.001
        if let frame {
            let position = NSValue(point: CGPoint(x: frame.midX, y: frame.midY))
            let bounds = NSValue(rect: CGRect(origin: .zero, size: frame.size))
            if animated && wasVisible {
                if layer.frame != frame {
                    Motion.sidebar.set(layer, "position", to: position, spring: spring)
                    Motion.sidebar.set(layer, "bounds", to: bounds, spring: spring)
                }
            } else {
                layer.removeAnimation(forKey: "position")
                layer.removeAnimation(forKey: "bounds")
                Motion.sidebar.transaction(nil) { layer.frame = frame }
            }
        } else if !animated {
            layer.removeAnimation(forKey: "position")
            layer.removeAnimation(forKey: "bounds")
        }
        let opacity: Float = visible ? 1 : 0
        if !animated {
            layer.removeAnimation(forKey: "opacity")
            if layer.opacity != opacity {
                Motion.sidebar.transaction(nil) { layer.opacity = opacity }
            }
            return
        }
        guard layer.opacity != opacity else { return }
        Motion.sidebar.set(layer, "opacity", to: opacity, fade: visible ? .fadeIn : .fadeOut)
    }
}
