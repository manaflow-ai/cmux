import AppKit

/// The asleep computer's mark in the Computer tab: a grey Chief with closed eyes and three z's
/// rising to its right (Lawrence's reference, 2026-11-04); waking, the same face with its eyes open
/// and no z's. A fixed grey, since it sits on the dark screen card in both light and dark themes.
/// Decorative: the note beside it says it.
@MainActor
final class HomeChiefComputerSleepFace: NSView {
    private static let grey = NSColor(white: 0.55, alpha: 1)  // colour-allow: on the dark screen card in both themes
    private static let featureColor = NSColor(white: 0.13, alpha: 1)  // colour-allow: the face's features, the screen card's dark
    private static let disc: CGFloat = 30
    /// The disc's center in the view (flipped); the z's take the room above and to the right.
    private static let center = NSPoint(x: 28, y: 30)
    static let discPath = NSBezierPath(ovalIn: NSRect(x: center.x - disc / 2, y: center.y - disc / 2, width: disc, height: disc))
    static let awakeEyesPath: NSBezierPath = {
        let path = NSBezierPath()
        for side: CGFloat in [-1, 1] {
            path.appendOval(in: NSRect(x: center.x + side * 4.75 - 2.2, y: center.y - 3.2, width: 4.4, height: 4.4))
        }
        return path
    }()
    static let sleepingEyesPath: NSBezierPath = {
        let path = NSBezierPath()
        for side: CGFloat in [-1, 1] {
            let point = NSPoint(x: center.x + side * 4.75, y: center.y - 0.2)
            path.appendOval(in: NSRect(x: point.x - 3.35, y: point.y - 1.25, width: 6.7, height: 3.4))
            for lobe: CGFloat in [-1, 1] {
                path.appendOval(in: NSRect(x: point.x + lobe * 1.6 - 1.6, y: point.y - 2.2, width: 3.2, height: 3.2))
            }
        }
        return path
    }()
    /// Oldest (highest, faintest) to newest.
    static let zStrokes: [(path: NSBezierPath, color: NSColor)] = [
        makeZ(at: NSPoint(x: center.x + 14.6, y: center.y - 27.2), width: 4.8, height: 5.4, line: 1, alpha: 0.3),
        makeZ(at: NSPoint(x: center.x + 22.5, y: center.y - 23.9), width: 4.6, height: 5, line: 1.25, alpha: 0.9),
        makeZ(at: NSPoint(x: center.x + 18.6, y: center.y - 18.7), width: 3.4, height: 3.75, line: 0.95, alpha: 0.65),
    ]

    /// Waking up: eyes open, no z's.
    var awake = false {
        didSet { if awake != oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 56, height: 45) }

    override func draw(_ dirtyRect: NSRect) {
        Self.grey.setFill()
        Self.discPath.fill()
        Self.featureColor.setFill()
        if awake {
            Self.awakeEyesPath.fill()
            return
        }
        Self.sleepingEyesPath.fill()
        for stroke in Self.zStrokes {
            stroke.color.setStroke()
            stroke.path.stroke()
        }
    }

    private static func makeZ(at point: NSPoint, width: CGFloat, height: CGFloat, line: CGFloat, alpha: CGFloat) -> (NSBezierPath, NSColor) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: point.x - width / 2, y: point.y - height / 2))
        path.line(to: NSPoint(x: point.x + width / 2, y: point.y - height / 2))
        path.line(to: NSPoint(x: point.x - width / 2, y: point.y + height / 2))
        path.line(to: NSPoint(x: point.x + width / 2, y: point.y + height / 2))
        path.lineWidth = line
        path.lineJoinStyle = .miter
        return (path, grey.withAlphaComponent(alpha))
    }
}
