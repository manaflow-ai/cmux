import AppKit

/// Takes dropped text, files and images.
final class DropZone: NSView {
    var log: ((String) -> Void)?
    private var over = false { didSet { needsDisplay = true } }
    private var last = "Drop text or files here"

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.string, .fileURL, .URL, .png, .tiff])
        setAccessibilityElement(true)
        setAccessibilityLabel("Drop zone")
        setAccessibilityRole(.group)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        (over ? NSColor.controlAccentColor.withAlphaComponent(0.25) : NSColor.quaternaryLabelColor).setFill()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        path.fill()
        NSColor.secondaryLabelColor.setStroke()
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
        (last as NSString).draw(in: bounds.insetBy(dx: 10, dy: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        over = true
        log?("drag: entered (\(sender.draggingPasteboard.types?.map(\.rawValue).joined(separator: ", ") ?? ""))")
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        over = false
        log?("drag: exited")
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        over = false
        let board = sender.draggingPasteboard
        if let urls = board.readObjects(forClasses: [NSURL.self]) as? [URL], let url = urls.first {
            last = "Dropped: \(url.isFileURL ? url.lastPathComponent : url.absoluteString)"
        } else if let text = board.string(forType: .string) {
            last = "Dropped: \(text)"
        } else if board.data(forType: .png) != nil || board.data(forType: .tiff) != nil {
            last = "Dropped: an image"
        }
        log?("drop: \(last)")
        needsDisplay = true
        return true
    }
}

/// Lights up under the pointer and shows the pointing hand: hover and cursor forwarding.
final class HoverZone: NSView {
    var log: ((String) -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Hover zone" }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        (hovering ? NSColor.systemGreen.withAlphaComponent(0.35) : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        ((hovering ? "Hovering (pointing hand)" : "Hover here") as NSString)
            .draw(in: bounds.insetBy(dx: 10, dy: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        log?("hover: entered")
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        log?("hover: exited")
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.pointingHand.set()
    }
}

/// The `--resize-markers` overlay: a magenta edge on the view's bounds, a green bar along its top and a yellow square
/// at its bottom right. It takes no clicks.
final class ResizeMarkers: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0, green: 0.85, blue: 0, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 30).fill()
        NSColor(srgbRed: 1, green: 0.9, blue: 0, alpha: 1).setFill()
        NSRect(x: bounds.width - 40, y: bounds.height - 40, width: 40, height: 40).fill()
        NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1).setStroke()
        let edge = NSBezierPath(rect: bounds.insetBy(dx: 3, dy: 3))
        edge.lineWidth = 6
        edge.stroke()
    }
}
