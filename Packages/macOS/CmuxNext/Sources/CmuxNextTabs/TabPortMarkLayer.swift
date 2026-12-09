import AppKit
import CmuxNextDesign
import QuartzCore

/// A port a terminal's program listens on (`5173`), from its machine's daemon (`terminal-ports`).
public struct TabPortMark: Hashable, Sendable {
    /// The mark's text: the port number.
    public var text: String
    /// What a click opens ("Open http://localhost:5173/ in the browser"), for the tooltip and VoiceOver.
    public var help: String

    public init(text: String, help: String) {
        self.text = text
        self.help = help
    }
}

/// The port mark of a terminal tab whose program listens: the port number in gray on a small-radius gray fill
/// (no color, no capsule), after the title, in the trailing cluster (`TabCell.TrailingMark.port`). A click opens the
/// page a Cmd-click on the printed address opens (`TabStripIntent.openPort`, ``TabPortMarkHit``). It draws only;
/// nothing opens by itself.
@MainActor
final class TabPortMarkLayer {
    private(set) var box: CALayer?

    /// Shows `mark` (nil or empty: none) in `parent` at `scale`; `colors` runs ``applyColors()`` in the cell's theme.
    func update(_ mark: TabPortMark?, in parent: CALayer, scale: CGFloat, colors: (() -> Void) -> Void) {
        guard let mark, !mark.text.isEmpty else {
            box?.removeFromSuperlayer()
            box = nil
            return
        }
        let box = box ?? {
            let box = CALayer()
            box.actions = TabCell.noActions
            box.cornerCurve = .continuous
            let label = ChromeTextLayer()
            label.actions = TabCell.noActions
            box.addSublayer(label)
            parent.addSublayer(box)
            self.box = box
            return box
        }()
        guard let label = box.sublayers?.first as? ChromeTextLayer else { return }
        label.contentsScale = scale
        label.font = Typography.caption
        label.string = mark.text
        colors(applyColors)
    }

    /// theme-scoped: callers run it inside the cell's `themeScope.perform`.
    func applyColors() {
        guard let box, let label = box.sublayers?.first as? ChromeTextLayer else { return }
        label.foregroundColor = Palette.textSecondary.cgColor
        box.backgroundColor = Palette.textSecondary.withAlphaComponent(0.12).cgColor
    }

    /// The mark's frame in its cell's coordinates while it shows (its click area), else nil.
    var rect: CGRect? {
        guard let box, box.opacity > 0, box.superlayer != nil else { return nil }
        return box.frame
    }

    /// Places the mark at the end of the title area when the title keeps a few characters; returns where the title
    /// must end. `pixel` rounds to the cell's device pixel grid.
    func layout(titleX: CGFloat, titleEnd: CGFloat, midY: CGFloat, pixel: (CGFloat) -> CGFloat) -> CGFloat {
        guard let box, let label = box.sublayers?.first as? ChromeTextLayer else { return titleEnd }
        let font = Typography.caption
        let inset = Metrics.space1
        let textWidth = min(ceil((label.string as NSString).size(withAttributes: [.font: font]).width), 40)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let width = textWidth + 2 * inset
        guard titleEnd - titleX - width - Metrics.space2 >= 48 else {
            box.opacity = 0
            return titleEnd
        }
        box.frame = CGRect(x: pixel(titleEnd - width), y: pixel(midY - lineHeight / 2), width: width, height: lineHeight)
        box.cornerRadius = 3
        label.frame = CGRect(x: inset, y: 0, width: textWidth, height: lineHeight)
        box.opacity = 1
        return titleEnd - width - Metrics.space2
    }
}

/// Whether a strip point is on a tab's port mark, with a little slack around the small mark; the x wins where the
/// slack reaches it.
@MainActor
enum TabPortMarkHit {
    static func contains(_ strip: TabStripView, _ id: TabID, _ point: CGPoint) -> Bool {
        guard let cell = strip.cells[id], let rect = cell.portMark.rect, !strip.isInCloseButton(id, point) else { return false }
        let local = strip.convert(point, to: strip.tabsClip)
        return rect.insetBy(dx: -2, dy: -3).contains(CGPoint(x: local.x - cell.frame.minX, y: local.y - cell.frame.minY))
    }
}
