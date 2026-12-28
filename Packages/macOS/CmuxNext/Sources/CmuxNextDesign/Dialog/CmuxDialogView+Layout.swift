import AppKit

extension CmuxDialogView {
    /// The scrolling box's height: at most ``CmuxDialogMetrics/linesMaxHeight``, ending halfway through a line, so the
    /// person sees the message goes on (a box that ends on a line's edge reads as the whole list, with no scroller
    /// shown until they scroll).
    static func cutHeight(_ labels: [ChromeLabel], spacing: CGFloat) -> CGFloat {
        let limit = CmuxDialogMetrics.linesMaxHeight
        var top: CGFloat = 0
        var cutoff = limit
        for label in labels {
            // Paragraphs can wrap or use different fonts. Measure at the same width as the stack.
            let height = label.intrinsicContentSize.height
            let font = LabelText.WholePointLines.metrics(of: label.font ?? Typography.cardMessage)
            let lineHeight = font.ascent + font.descent + font.leading
            let available = min(height, limit - top)
            if lineHeight > 0, available >= lineHeight / 2 {
                let line = ((available - lineHeight / 2) / lineHeight).rounded(.down)
                cutoff = top + (line + 0.5) * lineHeight
            }
            if top + height > limit { return cutoff }
            top += height + spacing
        }
        return limit
    }

    /// The width `buttons` need on one line.
    static func lineWidth(_ buttons: [CmuxDialogButtonView]) -> CGFloat {
        buttons.reduce(0) { $0 + $1.intrinsicContentSize.width } + Metrics.space2 * CGFloat(max(buttons.count - 1, 0))
    }

    /// The column of a card whose buttons stack, or need more than the text's column: as wide as the card, under the
    /// icon and the text. Stacked in the column beside the icon, they sat off the card's center.
    static func footer() -> NSStackView {
        let foot = NSStackView()
        foot.orientation = .vertical
        foot.alignment = .leading
        foot.spacing = CmuxDialogMetrics.spacing
        foot.translatesAutoresizingMaskIntoConstraints = false
        return foot
    }

    /// `head` (the icon and the text) over `foot`, with the card's padding around both.
    static func card(_ head: NSStackView, over foot: NSStackView, padding: CGFloat) -> NSStackView {
        head.edgeInsets = NSEdgeInsets()
        // A top-aligned row does not hold its views above its bottom: the icon would run into the buttons.
        for view in head.arrangedSubviews {
            view.bottomAnchor.constraint(lessThanOrEqualTo: head.bottomAnchor).isActive = true
        }
        let card = NSStackView(views: [head, foot])
        card.orientation = .vertical
        card.alignment = .leading
        card.spacing = CmuxDialogMetrics.buttonsGap
        card.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    /// The buttons on one line, right-aligned, when they fit in `width`; else stacked, each `width` wide and the
    /// default on top, as NSAlert stacks buttons that do not fit (a long locale).
    static func fillButtonRow(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = lineWidth(buttons)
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
        let needed = lineWidth(buttons)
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

    /// A stacked dialog's buttons (``CmuxDialogSpec/Layout/stacked``): one under another, each `width` wide; the default
    /// first, the other answers in the spec's order, the cancel answer last. Returned as drawn.
    static func fillStack(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) -> [CmuxDialogButtonView] {
        let order: (CmuxDialogButtonView) -> Int = { $0.button.role == .default ? 0 : $0.button.role == .cancel ? 2 : 1 }
        let stack = buttons.enumerated().sorted { (order($0.element), $0.offset) < (order($1.element), $1.offset) }.map(\.element)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = Metrics.space2
        for button in stack {
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        return stack
    }

    /// A safe-default dialog's destructive choices: quiet text buttons, leading, on one line when they fit in
    /// `width`, else one under another; never the card's width (they are not the answer to reach for).
    static func quietRow(_ buttons: [CmuxDialogButtonView], width: CGFloat) -> NSStackView {
        let row = NSStackView(views: buttons)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = lineWidth(buttons)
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

extension CmuxDialogView {
    /// The line that shows ``CmuxDialogSpec/error``.
    var errorLabel: ThemedLabel? {
        body.arrangedSubviews.first { $0.identifier?.rawValue == "cmux.dialog.error" } as? ThemedLabel
    }

    /// Shows `error` in the line that shows one, when it takes the same height, so nothing on the card moves; false
    /// changes nothing.
    func changeError(_ error: String) -> Bool {
        guard let label = errorLabel else { return false }
        let shown = label.stringValue, height = label.intrinsicContentSize.height
        label.stringValue = error
        guard label.intrinsicContentSize.height == height else {
            label.stringValue = shown
            return false
        }
        dialog.spec.error = error
        return true
    }
}
