import AppKit
import CmuxNextDesign

/// A flat press target of the Cloud v1 pane: a machine, a workspace, the fold chevron or Refresh. It lights under the
/// pointer; its labels are its subviews, so the whole of it takes the click.
final class ClassicCloudPressButton: ClickableButton {
    var onPress: (() -> Void)?
    /// The right-click's menu; nil shows none.
    var menuOnRightClick: (() -> NSMenu?)?
    /// The pointer came over it or left.
    var onHover: ((Bool) -> Void)?
    /// The person pulls it: a press that moves is a drag, and one that stays is a click.
    var onDrag: ((NSEvent) -> Void)?
    /// The fill it has without the pointer; nil: none.
    var restFill: (() -> NSColor)? { didSet { paint() } }
    /// Filled like a selected row (the open tab under a machine).
    var isSelected = false { didSet { if isSelected != oldValue { paint() } } }
    private var hovered = false {
        didSet {
            guard hovered != oldValue else { return }
            paint()
            onHover?(hovered)
        }
    }
    private var tracking: NSTrackingArea?

    init(label: String, image: NSImage? = nil) {
        super.init(frame: .zero)
        title = ""
        self.image = image
        imagePosition = image == nil ? .noImage : .imageOnly
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(label)
        target = self
        action = #selector(pressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The labels inside never take the click.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuOnRightClick?() ?? super.menu(for: event) }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func viewDidHide() {
        super.viewDidHide()
        hovered = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    /// Its fill in the theme of now.
    func paint() {
        performWithTheme {
            let fill = isSelected ? Palette.selectionFill : hovered && isEnabled ? (restFill == nil ? Palette.hoverFill : Palette.pressedFill) : restFill?()
            layer?.backgroundColor = fill?.cgColor
        }
    }

    /// How far a press moves before it is a drag.
    private static let dragDistance: CGFloat = 4

    /// Waits for the press to move or end; the button's own tracking would take the drag.
    override func mouseDown(with event: NSEvent) {
        guard let onDrag, isEnabled, let window else { return super.mouseDown(with: event) }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { pressed() }
                return
            }
            let (from, to) = (event.locationInWindow, next.locationInWindow)
            if hypot(to.x - from.x, to.y - from.y) >= Self.dragDistance { return onDrag(event) }
        }
    }

    @objc private func pressed() { onPress?() }
}
