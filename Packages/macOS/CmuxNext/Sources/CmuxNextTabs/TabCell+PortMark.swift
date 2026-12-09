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
/// (no color, no capsule), after the title. A click opens the page a Cmd-click on the printed address opens
/// (`TabStripIntent.openPort`). The mark draws only; nothing opens by itself.
extension TabCell {
    func updatePortMark() {
        guard let mark = item.portMark, !mark.text.isEmpty else {
            portLayer?.removeFromSuperlayer()
            portLayer = nil
            return
        }
        let box = portLayer ?? {
            let box = CALayer()
            box.actions = Self.noActions
            box.cornerCurve = .continuous
            let label = ChromeTextLayer()
            label.actions = Self.noActions
            box.addSublayer(label)
            layer.addSublayer(box)
            portLayer = box
            return box
        }()
        guard let label = box.sublayers?.first as? ChromeTextLayer else { return }
        label.contentsScale = scale
        label.font = Typography.caption
        label.string = mark.text
        themeScope.perform { applyPortMarkColors() }
    }

    /// theme-scoped: callers run it inside `themeScope.perform`.
    func applyPortMarkColors() {
        guard let box = portLayer, let label = box.sublayers?.first as? ChromeTextLayer else { return }
        label.foregroundColor = Palette.textSecondary.cgColor
        box.backgroundColor = Palette.textSecondary.withAlphaComponent(0.12).cgColor
    }

    /// The mark's frame in this cell's coordinates while it shows (its click area), else nil.
    var portMarkRect: CGRect? {
        guard let portLayer, portLayer.opacity > 0, portLayer.superlayer != nil else { return nil }
        return portLayer.frame
    }

    /// Places the mark at the end of the title area when the title keeps a few characters; returns where the title
    /// must end.
    func layoutPortMark(titleX: CGFloat, titleEnd: CGFloat, midY: CGFloat) -> CGFloat {
        guard let portLayer, let label = portLayer.sublayers?.first as? ChromeTextLayer else { return titleEnd }
        let font = Typography.caption
        let inset = Metrics.space1
        let textWidth = min(ceil((label.string as NSString).size(withAttributes: [.font: font]).width), 40)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let width = textWidth + 2 * inset
        guard titleEnd - titleX - width - Metrics.space2 >= 48 else {
            portLayer.opacity = 0
            return titleEnd
        }
        portLayer.frame = CGRect(x: pixel(titleEnd - width), y: pixel(midY - lineHeight / 2), width: width, height: lineHeight)
        portLayer.cornerRadius = 3
        label.frame = CGRect(x: inset, y: 0, width: textWidth, height: lineHeight)
        portLayer.opacity = 1
        return titleEnd - width - Metrics.space2
    }
}
