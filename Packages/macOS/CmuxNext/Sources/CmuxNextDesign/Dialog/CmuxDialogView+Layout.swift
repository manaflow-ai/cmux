import AppKit

extension CmuxDialogView {
    /// The scrolling box's height: ``CmuxDialogMetrics/linesMaxHeight``, or less to end halfway through a line (the lines'
    /// own `heights`; a font's pitch drifted onto a line's edge), so the person sees the message goes on: a box ending
    /// on an edge reads as the whole list. A message that fits whole under the bound keeps the bound and cuts none.
    static func cutHeight(_ heights: [CGFloat], spacing: CGFloat) -> CGFloat {
        var top: CGFloat = 0
        let middles = heights.map { height in defer { top += height + spacing }; return top + height / 2 }
        guard top - spacing > CmuxDialogMetrics.linesMaxHeight else { return CmuxDialogMetrics.linesMaxHeight }
        return middles.last { $0 <= CmuxDialogMetrics.linesMaxHeight } ?? middles.first ?? CmuxDialogMetrics.linesMaxHeight
    }

    /// The buttons on one line, right-aligned, when they fit in `width`; else stacked, each `width` wide and the
    /// default on top, as NSAlert stacks buttons that do not fit (a long locale).
    static func fillButtonRow(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = buttons.reduce(0) { $0 + $1.intrinsicContentSize.width }
            + row.spacing * CGFloat(max(buttons.count - 1, 0))
        guard needed > width else {
            row.orientation = .horizontal
            row.addArrangedSubview(NSView())
            for button in buttons { row.addArrangedSubview(button) }
            return
        }
        row.orientation = .vertical
        row.alignment = .leading
        // The spec draws the primary button last (rightmost); stacked, it goes first (top).
        for button in buttons.reversed() {
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
    }

    /// Settings Phase 1 sheet footer: secondary/cancel actions at the leading edge, the default action at the
    /// trailing edge when they fit in `width`; falls back to stacked full-width buttons in long locales.
    static func fillNeutralButtonRow(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = buttons.reduce(0) { $0 + $1.intrinsicContentSize.width }
            + row.spacing * CGFloat(max(buttons.count - 1, 0))
        guard needed <= width else {
            row.orientation = .vertical
            row.alignment = .leading
            for button in buttons.reversed() {
                row.addArrangedSubview(button)
                button.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            return
        }
        row.orientation = .horizontal
        let leading = buttons.filter { $0.button.role != .default }
        let trailing = buttons.filter { $0.button.role == .default }
        for button in leading { row.addArrangedSubview(button) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)
        for button in trailing { row.addArrangedSubview(button) }
    }

    /// A stacked dialog's buttons (``CmuxDialogSpec/Layout/stacked``): one under another, each `width` wide.
    static func fillStack(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = Metrics.space2
        for button in buttons {
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    /// A safe-default dialog's destructive choices: quiet text buttons, leading, on one line when they fit in
    /// `width`, else one under another; never the card's width (they are not the answer to reach for).
    static func quietRow(_ buttons: [CmuxDialogButtonView], width: CGFloat) -> NSStackView {
        let row = NSStackView(views: buttons)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = buttons.reduce(0) { $0 + $1.intrinsicContentSize.width } + row.spacing * CGFloat(max(buttons.count - 1, 0))
        row.orientation = needed > width ? .vertical : .horizontal
        row.alignment = row.orientation == .vertical ? .leading : .centerY
        return row
    }

    /// A floating prompt's header: the icon small, centered on the title beside it.
    static func header(_ icon: NSImage, _ title: NSView) -> NSStackView {
        let view = NSImageView(image: icon)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityElement(false)
        view.widthAnchor.constraint(equalToConstant: CmuxDialogMetrics.headerIconSize).isActive = true
        view.heightAnchor.constraint(equalToConstant: CmuxDialogMetrics.headerIconSize).isActive = true
        let row = NSStackView(views: [view, title])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = CmuxDialogMetrics.headerIconGap
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    /// The title's info circle: the card's ``CmuxDialogSpec/info`` in the themed tooltip on hover, in the
    /// secondary ink, as tall as the title's capitals.
    static func infoCircle(_ info: String, font: NSFont) -> ThemedImageView {
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize * 0.85, weight: .regular)
        let image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: info)?.withSymbolConfiguration(config)
        let view = ThemedImageView(image: image ?? NSImage())
        view.themeTint = { Palette.sheetText(.secondary) }
        view.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.info")
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.themedToolTip = info
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel(info)
        return view
    }
}
