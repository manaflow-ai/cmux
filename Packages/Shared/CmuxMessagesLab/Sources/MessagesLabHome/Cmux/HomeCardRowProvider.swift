import AppKit
import CmuxHomeCore
import CmuxHomeRender
import ImageIO
import os

/// cmux: the chat cards an agent writes in a ```` ```cmux-card ```` fence (CmuxHomeCore ``ChatCard``,
/// docs/cmux-next/chat-cards.md), drawn into the row bitmap like the approval card: a Screen Sharing card
/// (the machine, whether it answers, Open), a page card (its thumbnail, title, Open, larger in place) and a
/// question card (one button per option; a click sends the option's reply). A compare card is a picture
/// table (HomeMapping.cardParts maps it to one), so it draws as the before-and-after cards do.
///
/// Clicks come through ``HomeCardLayout/action(at:)`` (ChatController+Cards.swift); the projection acts on
/// them and fills each card's ``HomeCardPayload/Live`` (HomeProjection+Cards.swift).
final class HomeCardRowProvider: TranscriptCustomRowProvider {
    static let kind = "cmux.card"

    @MainActor static func install() {
        if CustomRows.provider(kind) == nil { CustomRows.register(HomeCardRowProvider()) }
    }

    /// The registered provider (nil: card fences stay code).
    static var installed: HomeCardRowProvider? { CustomRows.provider(kind) as? HomeCardRowProvider }

    /// The row for `card` (its fence's `body`), or nil for a compare card (a table) and a body that is not a card.
    static func part(body: String, live: HomeCardPayload.Live = .init()) -> Part? {
        guard let card = try? ChatCard.parse(body).get() else { return nil }
        if case .compare = card { return nil }
        return custom(HomeCardPayload(body: body, live: live)).map { .custom($0) }
    }

    static func custom(_ payload: HomeCardPayload) -> CustomPart? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return nil }
        return CustomPart(kind: kind, version: HomeDiagramRowProvider.version(String(decoding: data, as: UTF8.self)), payload: data)
    }

    static func payload(_ part: CustomPart) -> HomeCardPayload? { part.kind == kind ? part.decode(HomeCardPayload.self) : nil }

    // MARK: Thumbnails

    /// Thumbnails read from their files, by path (row bitmaps draw off the main thread).
    // Lock carve-out: drawRow is a synchronous call on the row bitmap threads; a tiny map read and written briefly.
    private static let images = OSAllocatedUnfairLock<[String: CGImage]>(initialState: [:])

    static func image(_ path: String) -> CGImage? {
        if let cached = images.withLock({ $0[path] }) { return cached }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        images.withLock { cache in
            if cache.count > 32 { cache.removeAll() }
            cache[path] = image
        }
        return image
    }

    // MARK: TranscriptCustomRowProvider

    var kind: String { Self.kind }
    var measuresOffMain: Bool { true }
    var drawsRow: Bool { true }
    func layout(for part: CustomPart) -> CustomRowLayout { .bubbleIncoming }
    func makeView() -> CustomRowPlatformView { CustomRowPlatformView() }
    func configure(_ view: CustomRowPlatformView, part: CustomPart, context: CustomRowContext) {}

    /// Copy, VoiceOver and previews read the card's Markdown (its link, its question and replies).
    func plainText(_ part: CustomPart) -> String? { Self.payload(part)?.card?.markdown }

    func measure(_ part: CustomPart, maxWidth: CGFloat) -> CGSize {
        Self.payload(part).map { HomeCardLayout($0, width: maxWidth).size } ?? .zero
    }

    func drawRow(_ part: CustomPart, in ctx: CGContext, rect: CGRect, context: CustomRowDrawContext) {
        guard let payload = Self.payload(part), let card = payload.card else { return }
        let l = HomeCardLayout(payload, width: rect.width)
        let ink = Fixture.incomingText
        func at(_ r: CGRect) -> CGRect { r.offsetBy(dx: rect.minX, dy: rect.minY) }
        switch card {
        case .screen:
            Self.drawScreenIcon(ctx, at(l.picture), ink: ink)
        case .preview(let page):
            Self.drawThumbnail(ctx, at(l.picture), payload.live, local: page.isLocal, bubble: rect)
        case .question:
            if let text = l.text { PartRenderer.drawText(ctx, text, in: rect, outgoing: false) }
        case .compare:
            break
        }
        if !l.title.isEmpty {
            TextDraw.line(l.title, font: HomeCardLayout.titleFont, color: ink, x: rect.minX + l.titleOrigin.x,
                          baseline: rect.minY + l.titleOrigin.y, in: ctx)
        }
        if let good = l.detailDot {
            let dot = CGRect(x: rect.minX + l.detailOrigin.x - 10, y: rect.minY + l.detailOrigin.y - 7, width: 6, height: 6)
            ctx.setFillColor((good ? NSColor.systemGreen : Fixture.secondaryText).cgColor)
            ctx.fillEllipse(in: dot)
        }
        if !l.detail.isEmpty {
            TextDraw.line(l.detail, font: HomeCardLayout.detailFont, color: Fixture.secondaryText, x: rect.minX + l.detailOrigin.x,
                          baseline: rect.minY + l.detailOrigin.y, in: ctx)
        }
        for button in l.buttons { Self.drawButton(ctx, button, in: at(button.frame), ink: ink) }
    }

    /// A pill: filled with the accent for the main action or a chosen answer, else a quiet tint of the text.
    static func drawButton(_ ctx: CGContext, _ button: HomeCardLayout.Button, in r: CGRect, ink: NSColor) {
        let accent = button.destructive ? NSColor.systemRed : Fixture.incomingLink
        let fill: NSColor = button.filled ? accent : ink.withAlphaComponent(0.1)
        let text: NSColor = button.filled ? .white : (button.destructive ? accent : ink)
        ctx.saveGState()
        ctx.setAlpha(button.enabled || button.filled ? 1 : 0.45)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: r.height / 2, cornerHeight: r.height / 2, transform: nil))
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()
        let font = HomeCardLayout.buttonFont
        let width = TextDraw.width(button.title, font: font)
        TextDraw.line(button.title, font: font, color: text, x: (r.midX - width / 2).rounded(),
                      baseline: (r.midY + (font.ascender + font.descender) / 2).rounded(), in: ctx)
        ctx.restoreGState()
    }

    /// A display: a rounded screen over a short stand, in a tinted square (no symbol font off the main thread).
    static func drawScreenIcon(_ ctx: CGContext, _ r: CGRect, ink: NSColor) {
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.setFillColor(Fixture.incomingLink.withAlphaComponent(0.16).cgColor)
        ctx.fillPath()
        let screen = CGRect(x: r.minX + 8, y: r.minY + 9, width: r.width - 16, height: r.height - 21)
        ctx.setStrokeColor(Fixture.incomingLink.cgColor)
        ctx.setLineWidth(1.6)
        ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
        ctx.strokePath()
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: r.midX, y: screen.maxY + 1))
        ctx.addLine(to: CGPoint(x: r.midX, y: screen.maxY + 4))
        ctx.move(to: CGPoint(x: r.midX - 5, y: screen.maxY + 4.5))
        ctx.addLine(to: CGPoint(x: r.midX + 5, y: screen.maxY + 4.5))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The page's thumbnail filling the card's top (the bubble's top corners clip it), or a quiet placeholder
    /// that says what a click does.
    static func drawThumbnail(_ ctx: CGContext, _ r: CGRect, _ live: HomeCardPayload.Live, local: Bool, bubble: CGRect) {
        ctx.saveGState()
        let radius = Fixture.bubbleRadius
        let clip = CGMutablePath()
        clip.addRoundedRect(in: CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height + radius), cornerWidth: radius, cornerHeight: radius)
        ctx.addPath(clip)
        ctx.addRect(CGRect(x: r.minX, y: r.maxY, width: r.width, height: radius))
        ctx.clip(using: .evenOdd)
        ctx.setFillColor(Fixture.incomingText.withAlphaComponent(0.06).cgColor)
        ctx.fill(r)
        if let path = live.thumbnail, let image = image(path) {
            // The page's top, as wide as the card (a tall page is cut at the bottom, never squeezed).
            let scale = r.width / CGFloat(image.width)
            let drawn = CGRect(x: r.minX, y: r.minY, width: r.width, height: CGFloat(image.height) * scale)
            ctx.interpolationQuality = .high
            ctx.translateBy(x: 0, y: drawn.minY + drawn.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: drawn)
        } else {
            let words = live.failed ? CmuxStrings.cardPageNoPreview
                : live.loading || local ? CmuxStrings.cardPageLoading : CmuxStrings.cardPageShowPreview
            let font = HomeCardLayout.detailFont
            let color = live.loading || local || live.failed ? Fixture.secondaryText : Fixture.incomingLink
            let width = TextDraw.width(words, font: font)
            TextDraw.line(words, font: font, color: color, x: (r.midX - width / 2).rounded(), baseline: (r.midY + 4).rounded(), in: ctx)
        }
        ctx.restoreGState()
        // A hairline between the picture and the words.
        ctx.setFillColor(Fixture.incomingText.withAlphaComponent(0.08).cgColor)
        ctx.fill(CGRect(x: r.minX, y: r.maxY - 0.5, width: r.width, height: 0.5))
    }
}
