import AppKit

final class GestureCanvas: NSView, NSMenuDelegate {
    var log: ((String) -> Void)?
    var accent: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    private var scale: CGFloat = 1
    private var angle: CGFloat = 0
    private var dot: NSPoint?
    private var pressure: Float = 0

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Gesture canvas" }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let side = min(bounds.width, bounds.height) * 0.35 * scale
        let transform = NSAffineTransform()
        transform.translateX(by: center.x, yBy: center.y)
        transform.rotate(byDegrees: angle)
        let square = NSBezierPath(rect: NSRect(x: -side / 2, y: -side / 2, width: side, height: side))
        square.transform(using: transform as AffineTransform)
        accent.withAlphaComponent(0.4 + CGFloat(pressure) * 0.6).setFill()
        square.fill()
        if let dot {
            NSColor.systemPink.setFill()
            NSBezierPath(ovalIn: NSRect(x: dot.x - 5, y: dot.y - 5, width: 10, height: 10)).fill()
        }
        ("Gestures: click, drag, pinch, rotate, swipe, force click" as NSString)
            .draw(at: NSPoint(x: 8, y: 6), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
    }

    private func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let at = point(event)
        dot = at
        log?("mouse: down \(Int(at.x)),\(Int(at.y)) clicks \(event.clickCount)")
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let at = point(event)
        dot = at
        log?("mouse: drag \(Int(at.x)),\(Int(at.y))")
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { log?("mouse: up") }
    override func rightMouseDown(with event: NSEvent) { log?("mouse: right down") ; super.rightMouseDown(with: event) }
    override func otherMouseDown(with event: NSEvent) { log?("mouse: other down (button \(event.buttonNumber))") }

    override func magnify(with event: NSEvent) {
        scale = min(max(scale * (1 + event.magnification), 0.3), 2.5)
        log?(String(format: "pinch: %+.2f -> %.2fx", event.magnification, scale))
        needsDisplay = true
    }

    override func rotate(with event: NSEvent) {
        angle += CGFloat(event.rotation)
        log?(String(format: "rotate: %+.1f deg", event.rotation))
        needsDisplay = true
    }

    override func swipe(with event: NSEvent) {
        log?("swipe: \(event.deltaX > 0 ? "left" : event.deltaX < 0 ? "right" : event.deltaY > 0 ? "up" : "down")")
    }

    override func smartMagnify(with event: NSEvent) {
        scale = scale > 1 ? 1 : 2
        log?("smart magnify: \(scale)x")
        needsDisplay = true
    }

    override func pressureChange(with event: NSEvent) {
        pressure = event.pressure
        log?(String(format: "force touch: stage %d pressure %.2f", event.stage, event.pressure))
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        log?("key: down \(event.keyCode) \"\(event.characters ?? "")\" mods \(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)")
    }

    override func keyUp(with event: NSEvent) { log?("key: up \(event.keyCode)") }

    override func scrollWheel(with event: NSEvent) {
        log?(String(format: "scroll: %.1f,%.1f precise %@ phase %lu", event.scrollingDeltaX, event.scrollingDeltaY,
                    event.hasPreciseScrollingDeltas ? "yes" : "no", event.phase.rawValue))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Canvas")
        menu.addItem(withTitle: "Reset", action: #selector(reset), keyEquivalent: "").target = self
        menu.delegate = self
        return Self.systemFree(menu)
    }

    /// `menu` with none of AppKit's own rows (Services, Writing Tools, the "Ask Siri" field): the app's
    /// `NSMenu.withoutSystemItems(_:)` (CmuxNextDesign), which this sample does not link.
    private static func systemFree(_ menu: NSMenu) -> NSMenu {
        menu.allowsContextMenuPlugIns = false
        if #available(macOS 15.2, *) { menu.automaticallyInsertsWritingToolsItems = false }
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) { log?("menu: opened") }
    func menuDidClose(_ menu: NSMenu) { log?("menu: closed") }

    @objc private func reset() {
        scale = 1
        angle = 0
        log?("menu: reset")
        needsDisplay = true
    }
}
