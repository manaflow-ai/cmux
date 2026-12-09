public import AppKit

extension ChromeLabel {
    /// A one-line label with attributed text (the `ChromeLabel` equivalent of
    /// `NSTextField(labelWithAttributedString:)`).
    public convenience init(labelWithAttributedString attributedString: NSAttributedString) {
        self.init(labelWithString: "")
        attributedStringValue = attributedString
        frame.size = naturalSize
    }

    /// Drawn state for attributed text that carries per-run foreground colors.
    struct ColoredDrawKey: Equatable {
        var text: NSAttributedString
        var shape: LabelText.Shape
        var size: CGSize
        var scale: CGFloat
        var smoothsStems: Bool
    }

    /// True when ``content`` carries explicit per-run foreground colors or attachments (highlighted
    /// search rows, two-tone footer hints, sidebar status lines) that cannot share one solid fill layer.
    var hasPerRunColors: Bool {
        guard hasRunAttributes, content.length > 0 else { return false }
        var found = false
        let all = NSRange(location: 0, length: content.length)
        content.enumerateAttribute(.foregroundColor, in: all) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        if found { return true }
        content.enumerateAttribute(.attachment, in: all) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// ``content`` styled with ``font`` and ``textColor`` for runs that omit them, with every run's
    /// foreground color resolved to concrete sRGB in the current drawing appearance.
    func resolvedColoredText() -> NSAttributedString {
        let styled = NSMutableAttributedString(attributedString: LabelText.styled(content, font: font, color: textColor ?? .labelColor))
        let all = NSRange(location: 0, length: styled.length)
        styled.enumerateAttribute(.foregroundColor, in: all) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let resolved = color.usingColorSpace(.sRGB) ?? NSColor(cgColor: color.cgColor) ?? color
            styled.addAttribute(.foregroundColor, value: resolved, range: range)
        }
        return styled
    }

    /// True when the label was previously drawn under a different ``ProcessFontSmoothing/chrome``
    /// (for example while detached from its window or hidden) and must redraw now.
    var isSmoothingStale: Bool {
        if let key = coloredDrawKey {
            return key.smoothsStems != ProcessFontSmoothing.chrome.smoothsStems
        }
        if let drawn {
            return drawn.weight != GlyphMask.weight(of: textColor?.cgColor)
        }
        return false
    }

    /// Draws per-run colored attributed text directly into ``glyphs`` as a regular sublayer of
    /// ``fill`` (no solid color mask), respecting ``ProcessFontSmoothing/chrome``.
    func updateColoredLayer(in layer: CALayer, scale: CGFloat) {
        layer.backgroundColor = drawsBackground ? backgroundColor?.cgColor : nil
        fill.backgroundColor = nil
        fill.mask = nil
        if glyphs.superlayer !== fill { fill.addSublayer(glyphs) }
        fill.isHidden = selection != nil
        if fill.frame != layer.bounds { fill.frame = layer.bounds }
        let resolved = resolvedColoredText()
        let key = ColoredDrawKey(text: resolved, shape: shape, size: bounds.size, scale: scale,
                                 smoothsStems: ProcessFontSmoothing.chrome.smoothsStems)
        guard coloredDrawKey != key else { return }
        coloredDrawKey = key
        drawn = nil
        if resolved.length > 0 { glyphDraws += 1 }
        glyphs.contents = resolved.length > 0
            ? GlyphMask.coloredImage(size: bounds.size, scale: scale) { ctx in
                LabelText.draw(resolved, shape: shape, in: bounds.size, context: ctx)
            }
            : nil
        GlyphMask.place(glyphs, in: fill, scale: scale)
    }
}

/// The label defaults of AppKit's label factories, read once.
struct LabelDefaults {
    var font: NSFont?
    var textColor: NSColor?
    var alignment: NSTextAlignment
    var lineBreakMode: NSLineBreakMode
    var wraps: Bool
    var maximumNumberOfLines: Int
    var truncatesLastVisibleLine: Bool
    var allowsDefaultTightening: Bool
    var lineBreakStrategy: NSParagraphStyle.LineBreakStrategy
    var isSelectable: Bool
    /// Content hugging and compression resistance per axis.
    var priorities: [(NSLayoutConstraint.Orientation, NSLayoutConstraint.Priority, NSLayoutConstraint.Priority)]

    static let label = LabelDefaults(NSTextField(labelWithString: ""))
    static let wrapping = LabelDefaults(NSTextField(wrappingLabelWithString: ""))

    init(_ field: NSTextField) {
        font = field.font
        textColor = field.textColor
        alignment = field.alignment
        lineBreakMode = field.lineBreakMode
        wraps = field.cell?.wraps ?? false
        maximumNumberOfLines = field.maximumNumberOfLines
        truncatesLastVisibleLine = field.cell?.truncatesLastVisibleLine ?? false
        allowsDefaultTightening = field.allowsDefaultTighteningForTruncation
        lineBreakStrategy = field.lineBreakStrategy
        isSelectable = field.isSelectable
        priorities = [NSLayoutConstraint.Orientation.horizontal, .vertical].map {
            ($0, field.contentHuggingPriority(for: $0), field.contentCompressionResistancePriority(for: $0))
        }
    }
}
