import AppKit
import CmuxNextDesign

/// `ProgressView`: with a `value` (0 to 1), a thin bar across the width, the done part in the scope's
/// primary ink over a quiet track (AppKit's inactive grey while its window is not key; it repaints when
/// the window gains or loses key); without one, the shared themed spinner
/// (`StatusIndicatorView.spinner()`, the app's loading glyph and clock), 16 points.
final class AppSceneProgressNSView: AppSceneNodeNSView {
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
        let rect: CGRect
        let value: Double?
    }

    private struct PaintKey: Equatable {
        let track: ColorKey
        let done: ColorKey
    }

    private let track = CALayer()
    private let done = CALayer()
    private let spinner = StatusIndicatorView.spinner()
    private static let spinnerSide: CGFloat = 16
    private static let barHeight: CGFloat = 4
    /// AppKit's inactive progress bar fill: an opaque (170, 170, 170) in light and dark (measured on the
    /// SwiftUI bar this view replaced, controls-tour-full 2026-11-09).
    private static let inactiveInk = NSColor(srgbRed: 170.0 / 255, green: 170.0 / 255, blue: 170.0 / 255, alpha: 1) // colour-allow: AppKit's own inactive bar grey, the same in every theme, not a theme ink
    /// Repaints on the window's key changes (the done part's ink follows them).
    private lazy var keyRepaint = KeyWindowRepaint(self)
    private var appliedValue: Double??
    private var appliedSpinning: Bool?
    private var appliedLayoutKey: LayoutKey?
    private var appliedPaintKey: PaintKey?
    var layoutApplyCount = 0
    var paintApplyCount = 0

    private static let barActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(),
    ]

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        for bar in [track, done] {
            bar.actions = Self.barActions
            bar.cornerRadius = Self.barHeight / 2
            layer?.addSublayer(bar)
        }
        addSubview(spinner)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
    }

    private var value: Double? { node.number("value").map { min(max($0, 0), 1) } }

    private func syncSpinning(_ spinning: Bool) {
        guard appliedSpinning != spinning else { return }
        appliedSpinning = spinning
        spinner.spin(spinning)
    }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let current = value
        if appliedValue != .some(current) {
            appliedValue = .some(current)
            let hideBar = current == nil
            if track.isHidden != hideBar { track.isHidden = hideBar }
            if done.isHidden != hideBar { done.isHidden = hideBar }
            if spinner.isHidden != !hideBar { spinner.isHidden = !hideBar }
            setAccessibilityValue(current)
        }
        syncSpinning(current == nil && window != nil)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncSpinning(value == nil && window != nil)
        keyRepaint.track()
    }

    override var contentNaturalWidth: CGFloat? { value == nil ? Self.spinnerSide : nil }

    override func contentHeight(width: CGFloat) -> CGFloat { value == nil ? Self.spinnerSide : Self.barHeight }

    override func layoutContent(in rect: CGRect) {
        let current = value
        let key = LayoutKey(rect: rect, value: current)
        if changeMotion == nil, appliedLayoutKey == key { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        if let current {
            let bar = CGRect(x: rect.minX, y: rect.midY - Self.barHeight / 2, width: rect.width, height: Self.barHeight)
            if track.frame != bar { track.frame = bar }
            // A new `value` with an `animation` grows or shrinks the done part from its width on screen.
            animateFrame(done, CGRect(x: bar.minX, y: bar.minY, width: bar.width * current, height: bar.height))
        } else {
            let side = Self.spinnerSide
            let spinnerFrame = CGRect(x: rect.minX, y: rect.midY - side / 2, width: side, height: side).integral
            if spinner.frame != spinnerFrame { spinner.frame = spinnerFrame }
        }
    }

    override func paint() { // theme-scoped
        let trackColor = Palette.hoverFill
        let doneColor = window?.isKeyWindow == true ? Palette.textPrimary : Self.inactiveInk
        let key = PaintKey(track: ColorKey(trackColor), done: ColorKey(doneColor))
        guard appliedPaintKey != key else { return }
        appliedPaintKey = key
        paintApplyCount += 1
        track.backgroundColor = trackColor.cgColor
        done.backgroundColor = doneColor.cgColor
    }
}
