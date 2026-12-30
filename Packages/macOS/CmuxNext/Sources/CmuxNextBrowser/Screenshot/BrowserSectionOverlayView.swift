import AppKit
import CmuxNextDesign

/// The content of ``BrowserSectionOverlay``: dims the page outside the
/// dragged rect, outlines it, and shows how to use it until a drag starts.
final class BrowserSectionOverlayView: NSView {
    private static let dimFillColor = NSColor.black.withAlphaComponent(0.35) // colour-allow: screenshot selection dim veil over captured page
    private static let strokeCGColor = NSColor.white.cgColor // colour-allow: high-contrast selection outline over dimmed capture

    /// Called once: the selection on mouse-up, or nil on Esc or a click.
    var onFinish: ((BrowserSectionSelection?) -> Void)?
    var onRequestRedraw: (@MainActor () -> Void)?
    private var selection: BrowserSectionSelection
    private let hint = NSTextField(labelWithString: String(
        localized: "browser.screenshotSection.hint", defaultValue: "Drag to capture a section. Press Esc to cancel.",
        bundle: .localizedModule))

    init(size: CGSize) {
        selection = BrowserSectionSelection(bounds: CGRect(origin: .zero, size: size))
        super.init(frame: CGRect(origin: .zero, size: size))
        autoresizingMask = [.width, .height]
        hint.font = .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis)
        hint.textColor = .white
        hint.alignment = .center
        hint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hint)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: centerYAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel(hint.stringValue)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        beginDrag(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        updateDrag(to: convert(event.locationInWindow, from: nil))
    }

    func beginDrag(at point: NSPoint) {
        selection.begin(at: point)
        hint.isHidden = true
        onRequestRedraw?()
        needsDisplay = true
    }

    func updateDrag(to point: NSPoint) {
        let previousRect = selection.rect
        selection.drag(to: point)
        guard selection.rect != previousRect else { return }
        onRequestRedraw?()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        selection.drag(to: convert(event.locationInWindow, from: nil))
        finish(selection.rect == nil ? nil : selection)
    }

    override func cancelOperation(_ sender: Any?) {
        finish(nil)
    }

    override func keyDown(with event: NSEvent) {
        // Esc arrives as cancelOperation through interpretKeyEvents.
        interpretKeyEvents([event])
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.dimFillColor.setFill()
        bounds.fill()
        guard let rect = selection.rect else { return }
        NSColor.clear.setFill()
        rect.fill(using: .copy)
        let inset = rect.insetBy(dx: 0.5, dy: 0.5)
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.setStrokeColor(Self.strokeCGColor)
            ctx.setLineWidth(1)
            ctx.stroke(inset)
        } else {
            NSColor.white.setStroke()
            NSBezierPath.stroke(inset)
        }
    }

    private func finish(_ selection: BrowserSectionSelection?) {
        let onFinish = self.onFinish
        self.onFinish = nil
        onFinish?(selection)
    }
}
