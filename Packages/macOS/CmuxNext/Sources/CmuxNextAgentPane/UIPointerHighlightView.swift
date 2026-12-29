public import AppKit
import CmuxNextDesign

/// The outline over the native element being pointed at, with a chip naming it ("Tab · notes.md"). It never
/// takes the mouse; one is reused for the whole pick.
@MainActor
public final class UIPointerHighlightView: NSView {
    private struct ShowKey: Equatable {
        let look: Look
        let chip: String
        let box: NSRect
        let size: NSSize
    }

    /// How the outline draws: `outline` (tint and 2pt ring, the default), `filled` (a stronger tint), `brackets`
    /// (corner marks only, the content stays clear).
    public enum Look: String, CaseIterable { case outline, filled, brackets }

    public private(set) var look: Look = .outline
    public private(set) var chip = ""
    private var box = NSRect.zero
    private(set) var cachedChipText: (chip: String, font: NSFont, text: NSAttributedString, width: CGFloat)?
    private var cachedFramePath: (look: Look, box: NSRect, path: NSBezierPath)?
    private var cachedPillPath: (rect: NSRect, path: NSBezierPath)?
    private var appliedShowKey: ShowKey?
    var showApplyCount = 0

    public static let chipHeight: CGFloat = 18

    /// The overlay's frame for an element at `frame` (window coordinates): the element plus the chip, above it
    /// when there is room, else below, else inside its top edge; never past the window's content.
    public static func frame(around frame: NSRect, in window: NSWindow) -> NSRect {
        let bounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
        let ring = frame.insetBy(dx: -2, dy: -2)
        var rect = ring
        if let y = chipY(box: ring, height: bounds.height) {
            rect = ring.union(NSRect(x: ring.minX, y: y, width: max(ring.width, 160), height: chipHeight))
        }
        return rect.intersection(bounds)
    }

    /// Where the chip sits (bottom edge, the same space as `box`): above, else below, else nil (inside the top).
    private static func chipY(box: NSRect, height: CGFloat) -> CGFloat? {
        if box.maxY + 2 + chipHeight <= height + 0.5 { return box.maxY + 2 }
        if box.minY - chipHeight - 2 >= -0.5 { return box.minY - chipHeight - 2 }
        return nil
    }

    public func show(_ element: UIPointerNativeElement, look: Look, outlineIn rect: NSRect, around frame: NSRect) {
        let nextChip = "\(element.kind.displayName) · \(element.title)"
        let nextBox = frame.insetBy(dx: -2, dy: -2).offsetBy(dx: -rect.minX, dy: -rect.minY)
        let key = ShowKey(look: look, chip: nextChip, box: nextBox, size: rect.size)
        guard appliedShowKey != key || self.frame.size != rect.size else { return }
        appliedShowKey = key
        showApplyCount += 1
        self.look = look
        chip = nextChip
        box = nextBox
        if self.frame.size != rect.size { setFrameSize(rect.size) }
        needsDisplay = true
    }

    func framePath(for look: Look, box: NSRect) -> NSBezierPath {
        if let cached = cachedFramePath, cached.look == look, cached.box == box { return cached.path }
        let path: NSBezierPath
        switch look {
        case .outline:
            path = NSBezierPath(rect: box.insetBy(dx: 1, dy: 1))
            path.lineWidth = 2
        case .filled:
            path = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
        case .brackets:
            let arm = min(10, box.width / 3, box.height / 3)
            path = NSBezierPath()
            let r = box.insetBy(dx: 1, dy: 1)
            for (corner, dx, dy) in [(NSPoint(x: r.minX, y: r.minY), arm, arm), (NSPoint(x: r.maxX, y: r.minY), -arm, arm),
                                     (NSPoint(x: r.minX, y: r.maxY), arm, -arm), (NSPoint(x: r.maxX, y: r.maxY), -arm, -arm)] {
                path.move(to: NSPoint(x: corner.x + dx, y: corner.y))
                path.line(to: corner)
                path.line(to: NSPoint(x: corner.x, y: corner.y + dy))
            }
            path.lineWidth = 2.5
        }
        cachedFramePath = (look, box, path)
        return path
    }

    func pillPath(for rect: NSRect) -> NSBezierPath {
        if let cached = cachedPillPath, cached.rect == rect { return cached.path }
        let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        cachedPillPath = (rect, path)
        return path
    }

    override public func draw(_ dirtyRect: NSRect) {
        let blue = NSColor.systemBlue
        switch look {
        case .outline:
            blue.withAlphaComponent(0.15).setFill()
            box.fill()
        case .filled:
            blue.withAlphaComponent(0.32).setFill()
            box.fill()
        case .brackets:
            break
        }
        blue.setStroke()
        framePath(for: look, box: box).stroke()
        let font = NSFont.systemFont(ofSize: TypeScale.caption, weight: TypeScale.emphasis)
        let text: NSAttributedString
        let textWidth: CGFloat
        if let cached = cachedChipText, cached.chip == chip, cached.font == font {
            (text, textWidth) = (cached.text, cached.width)
        } else {
            let built = NSAttributedString(string: chip, attributes: [.font: font, .foregroundColor: NSColor.white])
            let measured = ceil(built.size().width)
            cachedChipText = (chip, font, built, measured)
            (text, textWidth) = (built, measured)
        }
        let width = min(textWidth + 12, bounds.width)
        let inside = NSRect(x: max(box.minX, 0) + 4, y: min(box.maxY, bounds.height) - Self.chipHeight - 4, width: width, height: Self.chipHeight)
        let pill = Self.chipY(box: box, height: bounds.height)
            .map { NSRect(x: max(box.minX, 0), y: $0, width: width, height: Self.chipHeight) } ?? inside
        blue.setFill()
        pillPath(for: pill).fill()
        text.draw(with: pill.insetBy(dx: 6, dy: 2), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }
}
