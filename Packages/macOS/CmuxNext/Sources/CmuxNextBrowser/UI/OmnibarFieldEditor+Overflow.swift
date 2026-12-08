import AppKit
import CmuxNextDesign

/// An address longer than its field, while it edits: the editor's frame holds the whole line, a hidden end fades
/// out and the caret stays clear of the fade (`OmnibarLineOverflow`).
extension OmnibarFieldEditor {
    /// The laid-out line's glyphs in the text container, its line padding left out. Reads TextKit 2 when the view has
    /// it: asking a TextKit 2 view for its layout manager moves it to TextKit 1 for good.
    private func lineUsage(ensuringLayout: Bool) -> CGRect? {
        var usage: CGRect?
        if let layout = textLayoutManager {
            if ensuringLayout { layout.ensureLayout(for: layout.documentRange) }
            usage = layout.usageBoundsForTextContainer
        } else if let layoutManager, let textContainer {
            if ensuringLayout { layoutManager.ensureLayout(for: textContainer) }
            // TextKit 1 counts the padding of both ends in the used rect; TextKit 2 counts neither end's.
            let used = layoutManager.usedRect(for: textContainer), padding = textContainer.lineFragmentPadding
            usage = used.width >= 2 * padding ? used.insetBy(dx: padding, dy: 0) : used
        }
        // No line laid out yet reads as a null rect: no width to hold, nothing hidden.
        return usage.flatMap { $0.isNull || $0.isInfinite ? nil : $0 }
    }

    var pixelScale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// The width that holds the line where `textContainerOrigin` draws it, in whole pixels. AppKit sizes this view
    /// to the line where AppKit itself puts it, one line padding (2 pt) further left for a line wider than the clip
    /// view. The view cuts its text at its own bounds, so that width cut the last 2 pt of the address, and AppKit's
    /// scroll to the line's end stopped 2 pt short of it: the caret after the last letter stood outside the clip.
    func widthHoldingTheLine(_ width: CGFloat) -> CGFloat {
        guard let usage = lineUsage(ensuringLayout: false) else { return width }
        return max(width, ((textContainerOrigin.x + usage.maxX) * pixelScale).rounded(.up) / pixelScale)
    }

    /// The line in the field's coordinates; nil while the editor edits no field.
    func lineOverflow() -> OmnibarLineOverflow? {
        guard superview is NSClipView, let field = delegate as? NSTextField, let cell = field.cell,
              let usage = lineUsage(ensuringLayout: true) else { return nil }
        let box = cell.titleRect(forBounds: field.bounds)
        guard box.width > 0 else { return nil }
        let start = convert(textContainerOrigin, to: field).x
        let fade = min((cell as? EditorAlignedTextFieldCell)?.overflowFadeWidth ?? 0, box.width) // the resting line's (`drawLine`)
        return OmnibarLineOverflow(box: box.minX...box.maxX, lineStart: start, ink: (start + usage.minX)...(start + usage.maxX), fade: fade)
    }

    /// The caret's x at `index` of the text, in the field's coordinates.
    func caretX(at index: Int) -> CGFloat? {
        guard let field = delegate as? NSTextField else { return nil }
        if let layout = textLayoutManager {
            guard let content = layout.textContentManager, let location = content.location(content.documentRange.location, offsetBy: index) else { return nil }
            var x: CGFloat?
            layout.enumerateTextSegments(in: NSTextRange(location: location), type: .standard, options: [.upstreamAffinity]) { _, rect, _, _ in
                x = rect.minX
                return false
            }
            return x.map { convert(NSPoint(x: $0 + textContainerOrigin.x, y: 0), to: field).x }
        }
        guard let window else { return nil }
        let onScreen = firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)
        return field.convert(window.convertPoint(fromScreen: onScreen.origin), from: nil).x
    }

    /// After a text or selection change: the frame holds the line, the caret is clear of a fading end, the fade
    /// follows. A caret at the line's start is `scrollToLineStart`'s. A caret the pointer puts down stays where it
    /// is (`isTrackingMouse`): a line that moved under the pointer would give a double-click's second press another
    /// word. The next key or edit moves it clear.
    func settleLine() {
        if frame.width < widthHoldingTheLine(frame.width) { setFrameSize(frame.size) }
        let selection = selectedRange()
        if !isTrackingMouse, selection.length == 0, selection.location > 0, let clip = superview as? NSClipView, let line = lineOverflow(),
           let caret = caretX(at: selection.location) {
            let shift = line.shift(clearing: caret, scale: pixelScale)
            if shift != 0 { clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x + shift, y: clip.bounds.origin.y)) }
        }
        updateOverflowFade()
    }

    /// Out of a field (AppKit takes the editor out of its clip view when the field stops editing, also on an abort) the
    /// fade comes off that field's layer: the resting field fades its own line.
    func dropOverflowFade() {
        fadedLayer?.mask = nil
        fadedLayer = nil
    }

    /// Puts the fade over the field's hidden ends, or takes it off when the whole line shows. The mask is on the
    /// field's layer, whose coordinates do not scroll; it covers the clip view's margins past the field too. Every
    /// place the line can move calls this as it ends: AppKit scrolls and sizes this editor inside its selection, text,
    /// frame and layout calls, and the field lays out when its own size changes.
    func updateOverflowFade() {
        guard !isUpdatingFade, let clip = superview as? NSClipView, let field = delegate as? NSTextField, let layer = field.layer else { return }
        isUpdatingFade = true
        defer { isUpdatingFade = false }
        let span = field.bounds.union(clip.frame)
        guard let stops = lineOverflow()?.fadeStops(clipMinX: span.minX, clipWidth: span.width) else {
            if layer.mask === overflowFade { layer.mask = nil }
            fadedLayer = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overflowFade.contentsScale = pixelScale
        // A line height above and below the field, as the resting line's box: no glyph loses its top or bottom.
        overflowFade.frame = NSRect(x: span.minX, y: field.bounds.minY - field.bounds.height, width: span.width, height: 3 * field.bounds.height)
        overflowFade.startPoint = CGPoint(x: 0, y: 0.5)
        overflowFade.endPoint = CGPoint(x: 1, y: 0.5)
        overflowFade.locations = stops.map { NSNumber(value: Double($0.location)) }
        overflowFade.colors = stops.map { CGColor(gray: 0, alpha: $0.alpha) } // colour-allow: alpha-only coverage of the fade's mask; this colour is never seen
        if layer.mask !== overflowFade { layer.mask = overflowFade }
        fadedLayer = layer
        CATransaction.commit()
    }
}
