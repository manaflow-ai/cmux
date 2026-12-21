import AppKit
import CmuxMetalListCore
import CmuxNextDesign
import CoreText
import QuartzCore

// Text in a row: a `ChromeLabel`, a `ChromeTextLayer` (and the title's fade mask), a plain AppKit label.
extension SidebarMetalLayerCompiler {
    // MARK: Text

    /// A plain AppKit label (`SidebarRowView.attributedLabel`): its attributed string in its own run colors, at the
    /// text field cell's inset, the baseline its font's ascender below the top.
    mutating func emitField(_ field: NSTextField, frame: CGRect, opacity: CGFloat, tag: ListTag?,
                                    into b: inout ListDisplayBuilder) {
        guard !field.stringValue.isEmpty, let font = field.font else { return }
        let text = NSMutableAttributedString(attributedString: field.attributedStringValue)
        let all = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.font, in: all) { value, range, _ in if value == nil { text.addAttribute(.font, value: font, range: range) } }
        let base = field.textColor ?? .labelColor
        var resolved = ListColor.black
        field.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = ListColor(cgColor: base.cgColor) }
        text.enumerateAttribute(.foregroundColor, in: all) { value, range, _ in
            if value == nil { text.addAttribute(.foregroundColor, value: base, range: range) }
        }
        field.effectiveAppearance.performAsCurrentDrawingAppearance {
            text.enumerateAttribute(.foregroundColor, in: all) { value, range, _ in
                guard let color = value as? NSColor else { return }
                text.removeAttribute(.foregroundColor, range: range)
                text.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), value: color.cgColor, range: range)
            }
        }
        let padding = SidebarStyle.labelCellPadding
        let truncation: ListTruncation = switch field.lineBreakMode {
        case .byTruncatingTail: .tail
        case .byTruncatingHead: .head
        case .byTruncatingMiddle: .middle
        default: .none
        }
        let line = ListTextLine.make(text, maxWidth: max(0, frame.width - padding * 2), truncation: truncation, fonts: b.fonts)
        let x: CGFloat = switch field.alignment {
        case .right: frame.maxX - padding - line.width
        case .center: frame.minX + (frame.width - line.width) / 2
        default: frame.minX + padding
        }
        texts += 1
        let baseline = frame.minY + font.ascender.rounded()
        b.clip(frame) { b in b.text(line, at: CGPoint(x: x, y: baseline), color: resolved, opacity: opacity, tag: tag ?? .none) }
    }

    /// A ``ChromeLabel``: TextKit's line at the label's cell inset, the baseline its font's ascender rounded to a whole
    /// point below the top (`LabelText.WholePointLines`), in the color its fill layer resolved in the row's theme scope.
    mutating func emitLabel(_ label: ChromeLabel, frame: CGRect, opacity: CGFloat, tag: ListTag?,
                                    into b: inout ListDisplayBuilder) {
        guard !label.stringValue.isEmpty, let font = label.font else { return }
        let ink = Self.labelInk(label) ?? label.textColor.map { ListColor(cgColor: $0.cgColor) } ?? .black
        if let fill = label.layer?.backgroundColor, label.drawsBackground {
            b.rect(frame, fill: ListColor(cgColor: fill), opacity: opacity, tag: tag ?? .none)
        }
        let padding = SidebarStyle.labelCellPadding
        let available = max(0, frame.width - padding * 2)
        let text = NSMutableAttributedString(attributedString: label.attributedStringValue)
        let all = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.font, in: all) { value, range, _ in if value == nil { text.addAttribute(.font, value: font, range: range) } }
        text.removeAttribute(.foregroundColor, range: all)
        let truncation: ListTruncation = switch label.lineBreakMode {
        case .byTruncatingTail: .tail
        case .byTruncatingHead: .head
        case .byTruncatingMiddle: .middle
        default: .none
        }
        let line = ListTextLine.make(text, maxWidth: available, truncation: truncation, fonts: b.fonts)
        let x: CGFloat = switch label.alignment {
        case .right: frame.maxX - padding - line.width
        case .center: frame.minX + (frame.width - line.width) / 2
        default: frame.minX + padding
        }
        texts += 1
        let baseline = frame.minY + font.ascender.rounded()
        b.clip(frame) { b in
            b.text(line, at: CGPoint(x: x, y: baseline), color: ink, opacity: opacity, tag: tag ?? .none)
        }
    }

    /// The color a ``ChromeLabel`` shows: its glyph-masked fill layer's color (resolved in its theme scope).
    static func labelInk(_ label: ChromeLabel) -> ListColor? {
        label.layer?.sublayers?.first { $0.mask != nil && $0.backgroundColor != nil }?.backgroundColor.map(ListColor.init(cgColor:))
    }

    /// A ``ChromeTextLayer``: its line top-aligned, the baseline its ascender below the top on a whole pixel, the pen on
    /// a whole pixel, clipped to its bounds; its title fade mask, if any, as a fading clip.
    mutating func emitText(_ layer: ChromeTextLayer, frame: CGRect, opacity: CGFloat, tag: ListTag?,
                                   into b: inout ListDisplayBuilder) {
        guard !layer.string.isEmpty, let ink = layer.foregroundColor else { return }
        let font = layer.font
        let truncates = layer.truncation != nil
        let line = ListTextLine.make(layer.string, font: font, maxWidth: truncates ? frame.width : nil,
                                     truncation: truncates ? .tail : .none, fonts: b.fonts)
        let width = frame.width
        let offset: CGFloat = switch layer.alignmentMode {
        case .center: (width - line.width) / 2
        case .right: width - line.width
        default: 0
        }
        let pen = CGPoint(x: frame.minX + (offset * scale).rounded() / scale,
                          y: frame.minY + (font.ascender * scale).rounded() / scale)
        texts += 1
        let color = ListColor(cgColor: ink)
        let draw = { (b: inout ListDisplayBuilder) in
            b.clip(frame) { b in b.text(line, at: pen, color: color, opacity: opacity, tag: tag ?? .none) }
        }
        if let fade = Self.fade(of: layer, frame: frame) {
            b.clip(fade.clip, fadeTrailing: fade.trailing, fadeLeading: fade.leading) { draw(&$0) }
        } else {
            draw(&b)
        }
    }

    /// A horizontal gradient mask whose alpha rises from clear to opaque and falls back (`TitleFade`'s
    /// `[clear, opaque, opaque, clear, clear]`): the clip it leaves and the fade at its trailing (or leading) edge.
    static func fade(of layer: CALayer, frame: CGRect) -> (clip: CGRect, trailing: CGFloat, leading: CGFloat)? {
        guard let mask = layer.mask as? CAGradientLayer, abs(mask.startPoint.y - mask.endPoint.y) < 0.001,
              mask.endPoint.x > mask.startPoint.x, let colors = mask.colors as? [CGColor], colors.count >= 2 else { return nil }
        let alphas = colors.map { CGFloat($0.alpha) }
        let stops = (mask.locations?.map { CGFloat($0.doubleValue) }) ?? alphas.indices.map { CGFloat($0) / CGFloat(alphas.count - 1) }
        guard stops.count == alphas.count, let firstOpaque = alphas.firstIndex(where: { $0 > 0.99 }),
              let lastOpaque = alphas.lastIndex(where: { $0 > 0.99 }) else { return nil }
        // Points along the mask's band, in the Metal row's x.
        let span = mask.frame.width * (mask.endPoint.x - mask.startPoint.x)
        func x(_ stop: CGFloat) -> CGFloat { frame.minX + mask.frame.minX + mask.startPoint.x * mask.frame.width + stop * span }
        let start = firstOpaque > 0 ? x(stops[firstOpaque - 1]) : -CGFloat.greatestFiniteMagnitude / 4
        let end = lastOpaque < alphas.count - 1 ? x(stops[lastOpaque + 1]) : CGFloat.greatestFiniteMagnitude / 4
        let inStart = x(stops[firstOpaque]), outEnd = x(stops[lastOpaque])
        let lo = max(start, frame.minX - frame.width), hi = min(end, frame.maxX + frame.width)
        guard hi > lo else { return (CGRect(x: frame.minX, y: frame.minY, width: 0, height: frame.height), 0, 0) }
        let clip = CGRect(x: lo, y: frame.minY, width: hi - lo, height: frame.height)
        let trailing = end < CGFloat.greatestFiniteMagnitude / 8 ? max(0, end - outEnd) : 0
        let leading = trailing > 0.5 ? 0 : (start > -CGFloat.greatestFiniteMagnitude / 8 ? max(0, inStart - start) : 0)
        return (clip, trailing, leading)
    }
}
