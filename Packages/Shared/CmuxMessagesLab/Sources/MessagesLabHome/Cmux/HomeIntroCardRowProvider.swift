import AppKit
import CmuxHomeCore
import CoreGraphics
import CoreText
import Foundation

/// A card of a Chief's introduction (``HomeIntroCard``: the model pill, the starter prompts, the ways to connect an
/// agent, a setup failure) as a row of the transcript: a drawn custom row (CustomRows.swift, `.fullWidth`) like the
/// failed-turn card, at the bubbles' left edge and no wider than Chief's bubbles. It is in the same virtualized list
/// as the messages, so a message sent while it shows lands under it and moves nothing (user 2026-12-08).
///
/// The host writes every word (``HomeIntroCard`` is plain values) and gets a click back as the row's id and the
/// element's id (``ChatController/introCardAction``). The row has no live view: it draws in the row bitmap, on any
/// thread, from the part's payload and the host's icons (``setIcon(_:named:)``).
final class HomeIntroCardRowProvider: TranscriptCustomRowProvider {
    static let kind = "cmux.introCard"

    @MainActor static func install() {
        if CustomRows.provider(kind) == nil { CustomRows.register(HomeIntroCardRowProvider()) }
    }

    /// The registered provider, nil before the first Home transcript.
    static var registered: HomeIntroCardRowProvider? { CustomRows.provider(kind) as? HomeIntroCardRowProvider }

    static func part(_ card: HomeIntroCard) -> Part? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(card) else { return nil }
        return .custom(CustomPart(kind: kind, version: HomeDiagramRowProvider.version(String(decoding: data, as: UTF8.self)), payload: data))
    }

    static func card(_ part: CustomPart) -> HomeIntroCard? { part.kind == kind ? part.decode(HomeIntroCard.self) : nil }

    // MARK: Icons

    private let lock = NSLock()
    private var pictures: [String: CGImage] = [:]

    /// The picture an element's `icon` names (a harness's mark in the chat's ink), drawn by the host on the main thread.
    func setIcon(_ image: CGImage, named name: String) {
        lock.lock()
        pictures[name] = image
        lock.unlock()
    }

    func icon(_ name: String) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return pictures[name]
    }

    // MARK: Layout

    /// The cards' widest: Chief's bubbles' own (the onboarding lab's 432 pt column).
    static let column: CGFloat = 432

    struct Layout {
        enum Ink { case text, secondary, accent, onAccent }
        enum Fill { case quiet, strong, accent, card }
        struct Line { var text: String; var font: UIFont; var ink: Ink; var x: CGFloat; var baseline: CGFloat; var alpha: CGFloat = 1 }
        struct Box { var rect: CGRect; var radius: CGFloat; var fill: Fill; var stroke = true; var alpha: CGFloat = 1 }
        struct Icon { var name: String; var rect: CGRect }
        struct Glyph {
            enum Kind { case chevronDown, arrowRight }
            var kind: Kind
            var center: CGPoint
            var ink: Ink
        }
        struct Hit { var id: String; var rect: CGRect }

        var boxes: [Box] = []
        var rules: [CGRect] = []
        var icons: [Icon] = []
        var glyphs: [Glyph] = []
        var lines: [Line] = []
        var hits: [Hit] = []
        var size = CGSize.zero
    }

    private static var body: UIFont { Fixture.bodyFont }
    private static var strong: UIFont { HomeFonts.system(ofSize: 13, weight: .semibold) }
    private static var medium: UIFont { HomeFonts.system(ofSize: 13, weight: .medium) }
    private static var detail: UIFont { HomeFonts.system(ofSize: 12) }
    private static var caption: UIFont { HomeFonts.system(ofSize: 11, weight: .medium) }
    private static var small: UIFont { HomeFonts.system(ofSize: 11) }
    private static var mono: UIFont { HomeFonts.monospaced(ofSize: 11) }

    /// The baseline of one line of `font` centred in a band `height` tall whose top is `top` (y down).
    private static func baseline(_ font: UIFont, top: CGFloat, height: CGFloat) -> CGFloat {
        (top + height / 2 + (font.ascender + font.descender) / 2).rounded()
    }

    /// `text` broken into lines no wider than `width`, at most `limit` of them (the last ends in an ellipsis then).
    static func wrap(_ text: String, font: UIFont, width: CGFloat, limit: Int = 40) -> [String] {
        let ns = text as NSString
        guard ns.length > 0, width > 1 else { return [] }
        let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        var lines: [String] = []
        var start = 0
        while start < ns.length {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(width)))
            let range = NSRange(location: start, length: min(count, ns.length - start))
            let line = ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            start += range.length
            if lines.count + 1 == limit, start < ns.length {
                lines.append(fitted(line + "\u{2026}", font: font, width: width))
                break
            }
            lines.append(line)
        }
        return lines
    }

    /// `text` cut to `width` with an ellipsis at its end.
    static func fitted(_ text: String, font: UIFont, width: CGFloat) -> String {
        guard TextDraw.width(text, font: font) > width else { return text }
        var cut = String(text.prefix(400))
        while cut.count > 1, TextDraw.width(cut + "\u{2026}", font: font) > width { cut.removeLast() }
        return cut + "\u{2026}"
    }

    static func layout(_ card: HomeIntroCard, width: CGFloat) -> Layout {
        let column = max(140, min(width, Self.column))
        let pad: CGFloat = card.framed ? 14 : 0
        let inner = column - 2 * pad
        // Words on the page start where a bubble's words start; on a card of their own, at its padding.
        let textX = pad + (card.framed ? 0 : Fixture.bubblePadX)
        let textWidth = max(40, column - textX - pad - (card.framed ? 0 : Fixture.bubblePadX))
        var out = Layout()
        var y = pad
        // The elements, a run of plain options as one (they draw as one inset list).
        var groups: [[HomeIntroCard.Element]] = []
        for element in card.elements {
            if case .option(_, _, _, _, _, false) = element, let last = groups.last, case .option(_, _, _, _, _, false)? = last.first {
                groups.removeLast()
                groups.append(last + [element])
            } else {
                groups.append([element])
            }
        }
        for (place, run) in groups.enumerated() {
            guard let element = run.first else { continue }
            var gap: CGFloat = 10
            switch element {
            case .caption(let text):
                out.lines.append(.init(text: fitted(text, font: caption, width: textWidth), font: caption, ink: .secondary, x: textX,
                                       baseline: baseline(caption, top: y, height: 14)))
                y += 14
                gap = 7
            case .text(let text):
                for line in wrap(text, font: body, width: textWidth) {
                    out.lines.append(.init(text: line, font: body, ink: .text, x: textX, baseline: baseline(body, top: y, height: Fixture.lineHeight)))
                    y += Fixture.lineHeight
                }
            case .facts(let facts):
                for fact in facts {
                    var x = textX
                    if !fact.label.isEmpty {
                        out.lines.append(.init(text: fact.label, font: small, ink: .secondary, x: x, baseline: baseline(small, top: y, height: 15)))
                        x += ceil(TextDraw.width(fact.label, font: small)) + 6
                    }
                    for line in wrap(fact.value, font: mono, width: max(40, textX + textWidth - x), limit: 4) {
                        out.lines.append(.init(text: line, font: mono, ink: .secondary, x: x, baseline: baseline(mono, top: y, height: 15)))
                        y += 15
                    }
                }
            case let .pill(id, icon, title, detailText):
                let height: CGFloat = 32, side: CGFloat = 15, chevron: CGFloat = 11
                var x = pad + 10
                let fixed = 10 + (icon == nil ? 0 : side + 7) + 7 + chevron + 11
                let detailWidth = detailText.isEmpty ? 0 : ceil(TextDraw.width(detailText, font: detail)) + 7
                let room = max(20, inner - fixed)
                let shownDetail = min(detailWidth, room / 2)
                let shownTitle = fitted(title, font: strong, width: room - shownDetail)
                let titleWidth = ceil(TextDraw.width(shownTitle, font: strong))
                let rect = CGRect(x: pad, y: y, width: min(inner, fixed + titleWidth + shownDetail), height: height)
                out.boxes.append(.init(rect: rect, radius: height / 2, fill: .quiet))
                if let icon {
                    out.icons.append(.init(name: icon, rect: CGRect(x: x, y: y + ((height - side) / 2).rounded(), width: side, height: side)))
                    x += side + 7
                }
                out.lines.append(.init(text: shownTitle, font: strong, ink: .text, x: x, baseline: baseline(strong, top: y, height: height)))
                x += titleWidth + 7
                if shownDetail > 8 {
                    out.lines.append(.init(text: fitted(detailText, font: detail, width: shownDetail - 7), font: detail, ink: .secondary, x: x,
                                           baseline: baseline(strong, top: y, height: height)))
                }
                out.glyphs.append(.init(kind: .chevronDown, center: CGPoint(x: rect.maxX - 11 - chevron / 2, y: rect.midY + 0.5), ink: .secondary))
                out.hits.append(.init(id: id, rect: rect))
                y += height
                gap = 16
            case let .buttons(buttons, stacked):
                let height: CGFloat = 29
                var x = pad
                for (offset, button) in buttons.enumerated() {
                    let font = button.style == .primary ? medium : body
                    let title = fitted(button.title, font: font, width: inner - 28)
                    let buttonWidth = ceil(TextDraw.width(title, font: font)) + 28
                    if offset > 0, stacked || x + buttonWidth > pad + inner {
                        x = pad
                        y += height + 6
                    }
                    let rect = CGRect(x: x, y: y, width: buttonWidth, height: height)
                    let alpha: CGFloat = button.isEnabled ? 1 : 0.45
                    out.boxes.append(.init(rect: rect, radius: height / 2, fill: button.style == .primary ? .accent : .quiet,
                                           stroke: button.style != .primary, alpha: alpha))
                    out.lines.append(.init(text: title, font: font, ink: button.style == .primary ? .onAccent : .text, x: x + 14,
                                           baseline: baseline(font, top: y, height: height), alpha: alpha))
                    if button.isEnabled { out.hits.append(.init(id: button.id, rect: rect)) }
                    x += buttonWidth + 8
                }
                if !buttons.isEmpty { y += height }
            case let .option(id, icon, title, subtitle, _, prominent) where prominent:
                // One wide capsule (the Particle-1 option): the title over what it is, and an arrow in the accent's disc.
                let height: CGFloat = 52, side: CGFloat = 20, disc: CGFloat = 24
                let rect = CGRect(x: pad, y: y, width: inner, height: height)
                out.boxes.append(.init(rect: rect, radius: height / 2, fill: .strong))
                var x = pad + 16
                if let icon {
                    out.icons.append(.init(name: icon, rect: CGRect(x: x, y: y + (height - side) / 2, width: side, height: side)))
                    x += side + 11
                }
                let discRect = CGRect(x: rect.maxX - 14 - disc, y: y + (height - disc) / 2, width: disc, height: disc)
                let room = max(20, discRect.minX - 11 - x)
                out.lines.append(.init(text: fitted(title, font: strong, width: room), font: strong, ink: .text, x: x, baseline: baseline(strong, top: y + 9, height: 17)))
                out.lines.append(.init(text: fitted(subtitle, font: small, width: room), font: small, ink: .secondary, x: x,
                                       baseline: baseline(small, top: y + 27, height: 15)))
                out.boxes.append(.init(rect: discRect, radius: disc / 2, fill: .accent, stroke: false))
                out.glyphs.append(.init(kind: .arrowRight, center: CGPoint(x: discRect.midX, y: discRect.midY), ink: .onAccent))
                out.hits.append(.init(id: id, rect: rect))
                y += height
            case .option:
                // A run of plain options is one inset list with a hairline between its rows.
                let rowHeight: CGFloat = 44, side: CGFloat = 16, buttonHeight: CGFloat = 29
                let list = CGRect(x: pad, y: y, width: inner, height: rowHeight * CGFloat(run.count))
                out.boxes.append(.init(rect: list, radius: 22, fill: .quiet))
                for (offset, row) in run.enumerated() {
                    guard case let .option(id, icon, title, subtitle, action, _) = row else { continue }
                    let top = y + rowHeight * CGFloat(offset)
                    let textStart = pad + 16 + side + 10
                    if offset > 0 { out.rules.append(CGRect(x: textStart, y: top, width: max(0, list.maxX - textStart), height: 0.5)) }
                    if let icon {
                        out.icons.append(.init(name: icon, rect: CGRect(x: pad + 16, y: top + (rowHeight - side) / 2, width: side, height: side)))
                    }
                    var end = list.maxX - 7.5
                    if let action {
                        let buttonWidth = ceil(TextDraw.width(action, font: body)) + 28
                        let rect = CGRect(x: end - buttonWidth, y: top + (rowHeight - buttonHeight) / 2, width: buttonWidth, height: buttonHeight)
                        out.boxes.append(.init(rect: rect, radius: buttonHeight / 2, fill: .strong))
                        out.lines.append(.init(text: action, font: body, ink: .text, x: rect.minX + 14, baseline: baseline(body, top: rect.minY, height: buttonHeight)))
                        end = rect.minX - 12
                    }
                    let room = max(20, end - textStart)
                    let shownTitle = fitted(title, font: medium, width: room)
                    let titleWidth = ceil(TextDraw.width(shownTitle, font: medium))
                    out.lines.append(.init(text: shownTitle, font: medium, ink: .text, x: textStart, baseline: baseline(medium, top: top, height: rowHeight)))
                    if room - titleWidth - 8 > 24, !subtitle.isEmpty {
                        out.lines.append(.init(text: fitted(subtitle, font: detail, width: room - titleWidth - 8), font: detail, ink: .secondary,
                                               x: textStart + titleWidth + 8, baseline: baseline(medium, top: top, height: rowHeight)))
                    }
                    out.hits.append(.init(id: id, rect: CGRect(x: list.minX, y: top, width: list.width, height: rowHeight)))
                }
                y += list.height
            }
            if place + 1 < groups.count { y += gap }
        }
        y += pad
        if card.framed { out.boxes.insert(.init(rect: CGRect(x: 0, y: 0, width: column, height: y), radius: Fixture.bubbleRadius, fill: .card, stroke: false), at: 0) }
        out.size = CGSize(width: column, height: ceil(y))
        return out
    }

    /// The element at `point` (the row body's top-left origin), if it takes clicks.
    static func hit(at point: CGPoint, _ card: HomeIntroCard, width: CGFloat) -> String? {
        layout(card, width: width).hits.first { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }?.id
    }

    // MARK: TranscriptCustomRowProvider

    var kind: String { Self.kind }
    var measuresOffMain: Bool { true }
    var drawsRow: Bool { true }
    func layout(for part: CustomPart) -> CustomRowLayout { .fullWidth }
    func makeView() -> CustomRowPlatformView { CustomRowPlatformView() }
    func configure(_ view: CustomRowPlatformView, part: CustomPart, context: CustomRowContext) {}
    func plainText(_ part: CustomPart) -> String? { Self.card(part)?.label }
    func measure(_ part: CustomPart, maxWidth: CGFloat) -> CGSize {
        Self.card(part).map { Self.layout($0, width: maxWidth).size } ?? CGSize(width: maxWidth, height: 1)
    }

    func drawRow(_ part: CustomPart, in ctx: CGContext, rect: CGRect, context: CustomRowDrawContext) {
        guard let card = Self.card(part) else { return }
        let layout = Self.layout(card, width: rect.width)
        let text = Fixture.incomingText, secondary = Fixture.secondaryText
        func color(_ ink: Layout.Ink) -> UIColor {
            switch ink {
            case .text: text
            case .secondary: secondary
            case .accent: Fixture.outgoing
            case .onAccent: Fixture.outgoingText
            }
        }
        for box in layout.boxes {
            let r = box.rect.offsetBy(dx: rect.minX, dy: rect.minY)
            let fill: UIColor
            switch box.fill {
            case .quiet: fill = text.withAlphaComponent(0.05)
            case .strong: fill = text.withAlphaComponent(0.09)
            case .accent: fill = Fixture.outgoing
            case .card: fill = Fixture.incoming
            }
            let path = CGPath(roundedRect: r, cornerWidth: min(box.radius, r.height / 2), cornerHeight: min(box.radius, r.height / 2), transform: nil)
            ctx.saveGState()
            ctx.setAlpha(box.alpha)
            ctx.addPath(path)
            ctx.setFillColor(fill.cgColor)
            ctx.fillPath()
            if box.stroke {
                ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 0.25, dy: 0.25), cornerWidth: min(box.radius, r.height / 2),
                                   cornerHeight: min(box.radius, r.height / 2), transform: nil))
                ctx.setStrokeColor(text.withAlphaComponent(0.14).cgColor)
                ctx.setLineWidth(0.5)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
        ctx.setFillColor(text.withAlphaComponent(0.1).cgColor)
        for rule in layout.rules { ctx.fill(rule.offsetBy(dx: rect.minX, dy: rect.minY)) }
        for icon in layout.icons {
            guard let image = self.icon(icon.name) else { continue }
            let r = icon.rect.offsetBy(dx: rect.minX, dy: rect.minY)
            // The row's context is y down: an image draws upright through a flip about its own rect.
            ctx.saveGState()
            ctx.translateBy(x: r.minX, y: r.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(origin: .zero, size: r.size))
            ctx.restoreGState()
        }
        for glyph in layout.glyphs {
            let c = CGPoint(x: glyph.center.x + rect.minX, y: glyph.center.y + rect.minY)
            ctx.saveGState()
            ctx.setStrokeColor(color(glyph.ink).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            switch glyph.kind {
            case .chevronDown:
                ctx.move(to: CGPoint(x: c.x - 3.5, y: c.y - 1.75))
                ctx.addLine(to: CGPoint(x: c.x, y: c.y + 1.75))
                ctx.addLine(to: CGPoint(x: c.x + 3.5, y: c.y - 1.75))
            case .arrowRight:
                ctx.move(to: CGPoint(x: c.x - 4.5, y: c.y))
                ctx.addLine(to: CGPoint(x: c.x + 4.5, y: c.y))
                ctx.move(to: CGPoint(x: c.x + 1, y: c.y - 3.5))
                ctx.addLine(to: CGPoint(x: c.x + 4.5, y: c.y))
                ctx.addLine(to: CGPoint(x: c.x + 1, y: c.y + 3.5))
            }
            ctx.strokePath()
            ctx.restoreGState()
        }
        for line in layout.lines {
            TextDraw.line(line.text, font: line.font, color: color(line.ink).withAlphaComponent(line.alpha), x: rect.minX + line.x,
                          baseline: rect.minY + line.baseline, in: ctx)
        }
    }
}
