import AppKit
import CmuxNextDesign
import QuartzCore

/// Layer-hosting view under the rows that draws the drag gap as a plain
/// CALayer, animated with a CA spring. Group lines are views that move with
/// the rows (SidebarGroupLineViews, cx-ai79). The selection highlight is not
/// here: each selected row and item paints its own fill in place
/// (SIDEBAR-SELECTION-NO-TRAVEL-ANIMATION).
final class SidebarDecorationView: NSView {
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

    struct ThemeKey: Equatable {
        let hoverFill: ColorKey
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    private let gap = CALayer()
    private(set) var appliedThemeKey: ThemeKey?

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
        root.addSublayer(gap)
        // Flat gray gap: no rim, no shadow, no border.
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

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    func updateColors() {
        let scale = window?.backingScaleFactor ?? 2
        let cornerRadius = SidebarStyle.rowCornerRadius
        performWithTheme {
            let hoverFill = Palette.hoverFill
            let key = ColorKey(hoverFill, in: effectiveAppearance).map {
                ThemeKey(hoverFill: $0, cornerRadius: cornerRadius, scale: scale)
            }
            if let key, appliedThemeKey == key { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let bg = hoverFill.cgColor
                if gap.backgroundColor != bg { gap.backgroundColor = bg }
            }
            if gap.cornerRadius != cornerRadius { gap.cornerRadius = cornerRadius }
            CATransaction.commit()
            appliedThemeKey = key
        }
    }

    /// Moves the gap by `dy` at once, from where it shows now, with the rows
    /// and the scroll offset (the sidebar keeping what the user sees after a
    /// close; close-focus.md): no visible change.
    func shift(by dy: CGFloat) {
        let current = gap.presentation()?.frame ?? gap.frame
        if gap.animation(forKey: "position") != nil { gap.removeAnimation(forKey: "position") }
        if gap.animation(forKey: "bounds") != nil { gap.removeAnimation(forKey: "bounds") }
        let next = current.offsetBy(dx: 0, dy: dy)
        if gap.frame != next { Motion.sidebar.transaction(nil) { gap.frame = next } }
    }

    /// Shows the drag gap placeholder (nil hides it): springs it to `frame`
    /// from its on-screen position (a new move mid-glide retargets without a
    /// jump) and fades it in or out.
    func setGap(_ frame: CGRect?, animated: Bool) {
        updateColors()
        let layer = gap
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
                if layer.animation(forKey: "position") != nil { layer.removeAnimation(forKey: "position") }
                if layer.animation(forKey: "bounds") != nil { layer.removeAnimation(forKey: "bounds") }
                if layer.frame != frame { Motion.sidebar.transaction(nil) { layer.frame = frame } }
            }
        } else if !animated {
            if layer.animation(forKey: "position") != nil { layer.removeAnimation(forKey: "position") }
            if layer.animation(forKey: "bounds") != nil { layer.removeAnimation(forKey: "bounds") }
        }
        let opacity: Float = visible ? 1 : 0
        if !animated {
            if layer.animation(forKey: "opacity") != nil { layer.removeAnimation(forKey: "opacity") }
            if layer.opacity != opacity {
                Motion.sidebar.transaction(nil) { layer.opacity = opacity }
            }
            return
        }
        guard layer.opacity != opacity else { return }
        Motion.sidebar.set(layer, "opacity", to: opacity, fade: visible ? .fadeIn : .fadeOut)
    }
}
