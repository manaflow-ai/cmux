#if canImport(UIKit)
public import UIKit

/// The spinner as a UIKit view, in place of `UIActivityIndicatorView`: drawn in the view's
/// `tintColor` (secondary label ink unless set) and its ``role``'s style (or ``style``),
/// moving while it is in a window and animating; under Reduce Motion it fades instead of moving. VoiceOver reads it as loading.
public final class CmuxSpinnerView: UIView {
    private let spinnerLayer = CmuxSpinnerLayer()

    /// Whether it turns (`startAnimating()` / `stopAnimating()`).
    public private(set) var isAnimating = false

    /// Hides the view while it is stopped, as `UIActivityIndicatorView` does.
    public var hidesWhenStopped = true {
        didSet { if !isAnimating { isHidden = hidesWhenStopped } }
    }

    /// Whether Reduce Motion holds the spinner still: nil reads the system setting each time the spinner
    /// starts, stops or moves to a window; a host that tracks the setting (SwiftUI's
    /// `accessibilityReduceMotion`) passes it, so a change applies at once.
    public var reducesMotion: Bool? {
        didSet { if reducesMotion != oldValue { update() } }
    }

    /// The spinner's side, for its intrinsic size.
    public var side: CGFloat {
        // Only a real change: a SwiftUI host sets it on every update, and in a self-sizing cell
        // (UIHostingConfiguration with selfSizingInvalidation) each invalidation sizes the cell
        // again, which updates the host again, which set it again: the main thread never idled.
        didSet { if side != oldValue { invalidateIntrinsicContentSize() } }
    }

    /// The style it draws; nil follows its ``role``'s DEV switches, read each time it starts (a SwiftUI
    /// host sets it from the switches, so there a flip shows at once).
    public var style: CmuxSpinnerStyle? {
        didSet { if style != oldValue { applyStyle() } }
    }

    /// What it waits for, which picks its style when ``style`` is nil.
    public var role: CmuxSpinnerRole {
        didSet { if role != oldValue { applyStyle() } }
    }

    /// - Parameters:
    ///   - side: The spinner's side in points (20 is `UIActivityIndicatorView.medium`).
    ///   - role: What it waits for (its style).
    ///   - style: A fixed style; nil follows the role.
    public init(side: CGFloat = 20, role: CmuxSpinnerRole = .inline, style: CmuxSpinnerStyle? = nil) {
        self.side = side
        self.role = role
        self.style = style
        super.init(frame: CGRect(x: 0, y: 0, width: side, height: side))
        isUserInteractionEnabled = false
        layer.addSublayer(spinnerLayer)
        applyStyle()
        tintColor = .secondaryLabel
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "spinner.loading", defaultValue: "Loading", bundle: .module)
        accessibilityTraits = .updatesFrequently
        isHidden = hidesWhenStopped
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: Self, _) in
            view.resolveTint()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    override public var intrinsicContentSize: CGSize { CGSize(width: side, height: side) }

    /// The spinner's ink (`tintColor`), named as `UIActivityIndicatorView` names it.
    public var color: UIColor {
        get { tintColor }
        set { tintColor = newValue }
    }

    /// Shows the spinner and turns it.
    public func startAnimating() {
        applyStyle()
        isAnimating = true
        isHidden = false
        update()
    }

    /// Stops the turn; hides the view when `hidesWhenStopped`.
    public func stopAnimating() {
        isAnimating = false
        if hidesWhenStopped { isHidden = true }
        update()
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.frame = bounds
        CATransaction.commit()
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        update()
    }

    override public func tintColorDidChange() {
        super.tintColorDidChange()
        resolveTint()
    }


    private func resolveTint() {
        spinnerLayer.tint = tintColor.resolvedColor(with: traitCollection).cgColor
    }

    private func applyStyle() {
        spinnerLayer.spinnerStyle = style ?? .current(for: role)
    }

    private func update() {
        resolveTint()
        spinnerLayer.reducesMotion = reducesMotion ?? UIAccessibility.isReduceMotionEnabled
        spinnerLayer.animate(isAnimating && window != nil)
    }
}

#elseif canImport(AppKit)
public import AppKit

/// The spinner as an AppKit view, in place of `NSProgressIndicator`'s spinning style: drawn in
/// ``tint`` (secondary label ink unless set), turning while it is in a window and animating, still
/// under Reduce Motion. VoiceOver reads it as a busy indicator.
public final class CmuxSpinnerView: NSView {
    private let spinnerLayer = CmuxSpinnerLayer()

    /// Whether it turns (`startAnimation()` / `stopAnimation()`).
    public private(set) var isAnimating = false

    /// Hides the view while it is stopped, as `NSProgressIndicator.isDisplayedWhenStopped == false` does.
    public var hidesWhenStopped = true {
        didSet { if !isAnimating { isHidden = hidesWhenStopped } }
    }

    /// The spinner's ink.
    public var tint: NSColor = .secondaryLabelColor {
        didSet { resolveTint() }
    }

    /// Whether Reduce Motion holds the spinner still: nil reads the system setting each time the spinner
    /// starts, stops or moves to a window; a host that tracks the setting (SwiftUI's
    /// `accessibilityReduceMotion`) passes it, so a change applies at once.
    public var reducesMotion: Bool? {
        didSet { if reducesMotion != oldValue { update() } }
    }

    /// The spinner's side, for its intrinsic size.
    public var side: CGFloat {
        // Only a real change: a SwiftUI host sets it on every update, and in a self-sizing cell
        // (UIHostingConfiguration with selfSizingInvalidation) each invalidation sizes the cell
        // again, which updates the host again, which set it again: the main thread never idled.
        didSet { if side != oldValue { invalidateIntrinsicContentSize() } }
    }

    /// The style it draws; nil follows its ``role`` (on the Mac, the classic arc).
    public var style: CmuxSpinnerStyle? {
        didSet { if style != oldValue { applyStyle() } }
    }

    /// What it waits for, which picks its style when ``style`` is nil.
    public var role: CmuxSpinnerRole {
        didSet { if role != oldValue { applyStyle() } }
    }

    /// - Parameters:
    ///   - side: The spinner's side in points (16 is a small `NSProgressIndicator`).
    ///   - role: What it waits for (its style).
    ///   - style: A fixed style; nil follows the role.
    public init(side: CGFloat = 16, role: CmuxSpinnerRole = .inline, style: CmuxSpinnerStyle? = nil) {
        self.side = side
        self.role = role
        self.style = style
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        layer?.addSublayer(spinnerLayer)
        applyStyle()
        setAccessibilityElement(true)
        setAccessibilityRole(.busyIndicator)
        setAccessibilityLabel(String(localized: "spinner.loading", defaultValue: "Loading", bundle: .module))
        isHidden = hidesWhenStopped
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    override public var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    /// Shows the spinner and turns it. `sender` is ignored, as `NSProgressIndicator`'s is.
    public func startAnimation(_ sender: Any? = nil) {
        applyStyle()
        isAnimating = true
        isHidden = false
        update()
    }

    /// Stops the turn; hides the view when `hidesWhenStopped`. `sender` is ignored.
    public func stopAnimation(_ sender: Any? = nil) {
        isAnimating = false
        if hidesWhenStopped { isHidden = true }
        update()
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.frame = bounds
        CATransaction.commit()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        update()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        resolveTint()
    }


    private func resolveTint() {
        var color: CGColor?
        effectiveAppearance.performAsCurrentDrawingAppearance { color = tint.cgColor }
        spinnerLayer.tint = color
    }

    private func applyStyle() {
        spinnerLayer.spinnerStyle = style ?? .current(for: role)
    }

    private func update() {
        resolveTint()
        spinnerLayer.reducesMotion = reducesMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        spinnerLayer.animate(isAnimating && window != nil)
    }
}
#endif
