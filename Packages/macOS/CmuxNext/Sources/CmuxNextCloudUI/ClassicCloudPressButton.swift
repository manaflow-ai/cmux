import AppKit
import CmuxNextDesign

/// A flat press target of the Cloud v1 pane: a machine, a workspace, the fold chevron or Refresh. It lights under the
/// pointer; its labels are its subviews, so the whole of it takes the click.
final class ClassicCloudPressButton: ClickableButton {
    var onPress: (() -> Void)?
    /// The right-click's menu; nil shows none.
    var menuOnRightClick: (() -> NSMenu?)?
    /// Filled like a selected row (the open tab under a machine).
    var isSelected = false { didSet { if isSelected != oldValue { paint() } } }
    private var hovered = false { didSet { if hovered != oldValue { paint() } } }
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

    private func paint() {
        performWithTheme { layer?.backgroundColor = isSelected ? Palette.selectionFill.cgColor : hovered && isEnabled ? Palette.hoverFill.cgColor : nil }
    }

    @objc private func pressed() { onPress?() }
}
