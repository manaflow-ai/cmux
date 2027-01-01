package import AppKit
import CmuxNextDesignTokens

/// What every native tooltip draws on its glass (``TooltipMetrics``): the text, regular 12 pt in the
/// tooltip ink, one line that ends in an ellipsis past ``TooltipMetrics/maxWidth``, then the shortcut's keys as plain
/// glyphs in the hint ink (``CmuxDialogKeycapView``, ``CmuxDialogKeycapStyle/plainGlyph``, as the web's one key hint),
/// centred on the line and ending at the inline padding. ``TooltipPanel`` (a view's themed tooltip) and ``WebPopupHost`` (a
/// page's tooltip shown past its window's edge) both draw it, so the two never differ.
@MainActor
package final class TooltipContentView: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct SetKey: Equatable {
        let line: String
        let shortcut: String?
        let font: NSFont
    }

    private struct PaintKey: Equatable {
        let ink: ColorKey
        let hint: ColorKey
        let keycapID: ObjectIdentifier?
    }

    private struct LayoutKey: Equatable {
        let boundsSize: NSSize
        let scale: CGFloat
        let line: String
        let font: NSFont?
        let keycapID: ObjectIdentifier?
    }

    let text = ChromeLabel(labelWithString: "")
    /// The keycap of the shortcut; nil while there is none.
    private(set) var keycap: CmuxDialogKeycapView?
    private var shortcut: String?
    private var appliedSetKey: SetKey?
    private var appliedPaintKey: PaintKey?
    private var appliedLayoutKey: LayoutKey?
    var setApplyCount = 0
    var paintApplyCount = 0
    var layoutApplyCount = 0

    package override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        text.isSelectable = false
        text.drawsBackground = false
        // One line (a1315: a tooltip is the control's name and its shortcut): a long name ends in an ellipsis.
        text.maximumNumberOfLines = 1
        text.lineBreakMode = .byTruncatingTail
        text.truncatesLastVisibleLine = true
        text.translatesAutoresizingMaskIntoConstraints = true
        addSubview(text)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    package override var isFlipped: Bool { true }
    package override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The person's Interface Size.
    package static var scale: CGFloat { Typography.userScale }

    /// The tooltip's font: regular, the detail step of the type scale.
    static var font: NSFont { Typography.system(.default, size: TooltipMetrics.fontSize * scale, weight: .regular) }

    /// Shows `value`'s first line and, when it is not empty, `shortcut`'s keys on a keycap.
    package func set(text value: String, shortcut: String?) {
        let font = Self.font
        let line = Self.firstLine(value)
        let keys = shortcut?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = keys?.isEmpty == false ? keys : nil
        let key = SetKey(line: line, shortcut: next, font: font)
        guard appliedSetKey != key || (next != nil && keycap == nil) else { return }
        appliedSetKey = key
        appliedLayoutKey = nil
        setApplyCount += 1

        if text.font != font { text.font = font }
        if text.stringValue != line { text.stringValue = line }
        if next != self.shortcut || (next != nil && keycap == nil) {
            keycap?.removeFromSuperview()
            keycap = next.map { keys in
                let made = CmuxDialogKeycapView(keys.keycapText, style: .plainGlyph)
                made.translatesAutoresizingMaskIntoConstraints = true
                addSubview(made)
                return made
            }
            self.shortcut = next
            appliedPaintKey = nil
        }
        needsLayout = true
    }

    /// Colors the text (`ink`) and the shortcut's keys (`hint`).
    package func paint(ink: NSColor, hint: NSColor) {
        let key = PaintKey(ink: ColorKey(ink), hint: ColorKey(hint), keycapID: keycap.map(ObjectIdentifier.init))
        guard appliedPaintKey != key else { return }
        appliedPaintKey = key
        paintApplyCount += 1
        text.textColor = ink
        keycap?.paint(ink: ink, glyph: hint)
    }

    /// The first line of `value`, trimmed: a tooltip is one line, so a second never shows.
    static func firstLine(_ value: String) -> String {
        let trimmedStart = value.drop(while: \.isNewline)
        guard !trimmedStart.isEmpty else { return "" }
        return trimmedStart.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
    }

    /// The keys' size (their glyphs' natural size), zero without them.
    private var keycapSize: NSSize {
        guard let keycap else { return .zero }
        let natural = keycap.label.naturalSize
        return NSSize(width: ceil(natural.width), height: ceil(natural.height))
    }

    /// The surface's size for the current text: as narrow as its one line, at most `maxWidth` wide (David Beyer,
    /// 2026-11-20: tooltips "look strangely wide"); past it the text ends in an ellipsis.
    package func fittingSurfaceSize(maxWidth: CGFloat = TooltipMetrics.maxWidth * TooltipContentView.scale) -> NSSize {
        let scale = Self.scale
        let padBlock = TooltipMetrics.paddingBlock * scale
        let padInline = TooltipMetrics.paddingInline * scale
        let key = keycapSize
        // With keys, they end at the inline padding, and the gap sits between them and the text.
        let trailing = keycap == nil ? padInline : padInline + key.width + TooltipMetrics.keycapGap * scale
        // The label's natural frame holds its line padding each side of the glyphs; the surface counts the glyphs.
        let natural = text.naturalSize
        let glyphs = min(natural.width - LabelText.padding * 2, max(1, maxWidth - padInline - trailing))
        // One line is one height, keys or not.
        let line = max(natural.height, TooltipMetrics.lineHeight * scale)
        return NSSize(width: ceil(padInline + glyphs + trailing), height: ceil(line + padBlock * 2))
    }

    package override func layout() {
        super.layout()
        let scale = Self.scale
        let layoutKey = LayoutKey(
            boundsSize: bounds.size,
            scale: scale,
            line: text.stringValue,
            font: text.font,
            keycapID: keycap.map(ObjectIdentifier.init)
        )
        guard appliedLayoutKey != layoutKey else { return }
        appliedLayoutKey = layoutKey
        layoutApplyCount += 1

        let padInline = TooltipMetrics.paddingInline * scale
        let key = keycapSize
        let trailing = keycap == nil ? padInline : padInline + key.width + TooltipMetrics.keycapGap * scale
        // The label's frame: its line plus its own line padding (LabelText.padding) each side of the glyphs, cut to
        // the room before the keycap (its text then ends in an ellipsis).
        let natural = text.naturalSize
        let textSize = NSSize(width: min(natural.width, max(1, bounds.width - padInline - trailing) + LabelText.padding * 2),
                              height: natural.height)
        // The text sits in the middle of the surface, centred on the keycap.
        let middleY = (bounds.height - textSize.height) / 2
        let textY = middleY.rounded()
        // The frame starts the label's padding early, so its glyphs (not its frame) start at the inline padding
        // and end where fittingSurfaceSize measured them, the keycap gap before the keycap. The width is not rounded
        // up: the origin is whole, so the glyphs stay sharp, and a rounded width would reach past the gap.
        let textFrame = NSRect(x: padInline - LabelText.padding, y: textY, width: textSize.width, height: ceil(textSize.height))
        if text.frame != textFrame { text.frame = textFrame }
        if let keycap {
            // Centred on the line, as a menu's shortcut is: the label's own line height (the font's, in whole points),
            // not the nominal ``TooltipMetrics/lineHeight``, from the text's unrounded place, so an odd line (15 pt
            // at 12 pt) does not round the text and then the keycap down a point each.
            let y = (middleY + (textSize.height - key.height) / 2).rounded()
            let keycapFrame = NSRect(x: bounds.width - padInline - key.width, y: y,
                                     width: key.width, height: key.height)
            if keycap.frame != keycapFrame { keycap.frame = keycapFrame }
        }
    }
}
