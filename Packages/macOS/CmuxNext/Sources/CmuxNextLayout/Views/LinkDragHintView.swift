import AppKit
import CmuxNextDesign

/// The hint a link drag shows over the layout (``LayoutRootView`` link Shift drag): "Hold Shift to open as split",
/// classic's words and place (`FileDropHintBadgeView`, Lawrence Chen 3887dd4174cd, 2026-05-07: a Liquid Glass pill
/// centered on the pane under the pointer). It shows at once (no fade in: Lawrence 2026-12-03, menus and drops appear
/// instantly) and leaves with an opacity-only fade. It never takes the mouse or a drag.
final class LinkDragHintView: NSView {
    private let glass: GlassPanelView
    private let label = NSTextField(labelWithString: "")
    /// The hide in flight; a show in between stops it from hiding the new hint.
    private var generation = 0
    private(set) var isShowing = false
    private static let height: CGFloat = 30

    override init(frame: NSRect) {
        glass = Glass.makePanel(style: .regular, cornerRadius: Self.height / 2)
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        alphaValue = 0
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        label.font = .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var text: String { label.stringValue }

    /// The width `label` needs for its whole text on one line: the text's own size plus the cell's padding. The
    /// truncating label's intrinsic width came up short (2026-12-04 live run: the pill read "Hold Shift to open as s…").
    static func textWidth(_ label: NSTextField) -> CGFloat {
        let text = (label.stringValue as NSString).size(withAttributes: [.font: label.font ?? .systemFont(ofSize: TypeScale.body)]).width
        return ceil(max(text + 6, label.cell?.cellSize.width ?? 0, label.intrinsicContentSize.width))
    }

    /// Shows `text` centered on `target`, kept inside `container` (both in the superview's coordinates), at once.
    func show(_ text: String, centeredIn target: CGRect, within container: CGRect) {
        generation &+= 1
        if label.stringValue != text {
            label.stringValue = text
            setAccessibilityLabel(text)
        }
        let width = min(max(160, Self.textWidth(label) + Metrics.space2 * 4), max(1, container.width - 16))
        let size = CGSize(width: width, height: Self.height)
        let origin = CGPoint(x: min(max(target.midX - width / 2, container.minX + 8), max(container.minX + 8, container.maxX - width - 8)),
                             y: min(max(target.midY - size.height / 2, container.minY + 8), max(container.minY + 8, container.maxY - size.height - 8)))
        let frame = CGRect(origin: origin, size: size).integral
        if self.frame != frame {
            self.frame = frame
            glass.frame = CGRect(origin: .zero, size: size)
            let textHeight = label.intrinsicContentSize.height
            label.frame = CGRect(x: Metrics.space2 * 2, y: (size.height - textHeight) / 2, width: size.width - Metrics.space2 * 4, height: textHeight)
        }
        guard !isShowing || alphaValue < 1 else { return }
        isShowing = true
        isHidden = false
        layer?.removeAllAnimations()
        alphaValue = 1
    }

    /// Fades the hint out (opacity only); `animated` false hides it at once.
    func hide(animated: Bool = true) {
        guard isShowing else { return }
        isShowing = false
        generation &+= 1
        let current = generation
        guard animated else {
            alphaValue = 0
            isHidden = true
            return
        }
        Motion.overlays.animate(.fadeOut, in: self, { self.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, self.generation == current else { return }
            self.isHidden = true
        })
    }
}
