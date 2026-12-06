import AppKit
import os

/// cmux: draws ``HomeActionCard``s in the Home transcript as Liquid Glass cards, into the row
/// bitmap like the approval and failed-turn cards (Home hosts no live views). Glass here is a
/// translucent fill over whatever is behind the transcript, a light rim brighter at the top
/// (the specular edge), a soft shadow, and controls that are small-radius rectangles (never
/// capsules). The progress is the button's fill, so the eye stays on the one control.
///
/// Every state is in the payload (``HomeActionCardState``), which ``HomeProjection`` replaces as the
/// opener reports, so each whole percent redraws one row. What does not change with the state (the glass,
/// shadow, glyph tile, title, button body) is drawn once per card shape into a cached plate; a redraw is the
/// plate, the progress fill and two short lines of text.
final class HomeActionCardRowProvider: TranscriptCustomRowProvider {
    static let kind = "cmux.actionCard"

    /// The glass's gradients and glyph bitmaps, made once for this provider (row bitmaps draw on many threads).
    let glass = HomeGlass()
    /// Byte counts for the download line (formatting is thread safe; one formatter, not one per call).
    private let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    /// What a plate depends on: the look, the size, the appearance, the device scale, the ink and the
    /// words and glyphs that do not change with the percent.
    private struct PlateKey: Hashable {
        var style: HomeActionCardStyle
        var width: Int
        var dark: Bool
        var scale: Int
        var ink: Int
        var title: String
        var glyph: String
        var dot: Int
    }
    // Lock carve-out: plates are made once and read from the row bitmap threads.
    private let plates = OSAllocatedUnfairLock<[PlateKey: CGImage]>(initialState: [:])

    @MainActor static func install() {
        if CustomRows.provider(kind) == nil { CustomRows.register(HomeActionCardRowProvider()) }
    }

    static var installed: Bool { CustomRows.provider(kind) != nil }

    static func part(_ card: HomeActionCard) -> Part? { custom(card).map { .custom($0) } }

    static func custom(_ card: HomeActionCard) -> CustomPart? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(card) else { return nil }
        return CustomPart(kind: kind, version: HomeDiagramRowProvider.version(String(decoding: data, as: UTF8.self)), payload: data)
    }

    static func payload(_ part: CustomPart) -> HomeActionCard? {
        part.kind == kind ? part.decode(HomeActionCard.self) : nil
    }

    // MARK: Words

    static func title(_ card: HomeActionCard) -> String {
        card.pullRequest.map(CmuxStrings.actionCardDevBuildPR) ?? CmuxStrings.actionCardDevBuild
    }

    /// What the state line says ("Downloading 37% · 129 MB / 349 MB").
    static func status(_ s: HomeActionCardState, bytes: ByteCountFormatter? = nil) -> String? {
        switch s.phase {
        case .unknown: return nil
        case .absent: return CmuxStrings.actionCardAbsent
        case .installed: return CmuxStrings.actionCardInstalled
        case .checking: return CmuxStrings.actionCardChecking
        case .downloading:
            var line = CmuxStrings.actionCardDownloading
            if let p = s.percent { line += " \(p)%" }
            if let r = s.receivedBytes, let t = s.totalBytes, t > 0 {
                func text(_ n: Int64) -> String { bytes?.string(fromByteCount: n) ?? ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
                line += " \u{00B7} " + text(r) + " / " + text(t)
            }
            return line
        case .preparing: return CmuxStrings.actionCardPreparing
        case .fleet: return CmuxStrings.actionCardFleet
        case .opening: return CmuxStrings.actionCardOpening
        case .ready: return CmuxStrings.actionCardOpened
        case .failed: return s.detail ?? CmuxStrings.actionCardFailed
        }
    }

    /// The button's word: the percent while it works, Show once opened, else Open (after a failure the line says
    /// why, and the click tries again: no separate retry prompt).
    static func buttonTitle(_ s: HomeActionCardState) -> String {
        switch s.phase {
        case .downloading, .preparing: return "\(s.percent ?? 0)%"
        case .checking, .fleet, .opening: return "\u{2026}"
        case .ready: return CmuxStrings.actionCardShow
        case .unknown, .absent, .installed, .failed: return CmuxStrings.actionCardOpen
        }
    }

    static func plain(_ card: HomeActionCard) -> String {
        [title(card), card.id, status(card.state), card.url].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    // MARK: Layout

    struct Layout: Equatable {
        /// The glass shape in the row body (top-left origin).
        var card: CGRect
        var button: CGRect
        var radius: CGFloat
        var size: CGSize
    }

    static let cardWidth: CGFloat = 360
    static let cardHeight: CGFloat = 58
    static let buttonWidth: CGFloat = 300
    static let buttonHeight: CGFloat = 40
    static let shadowRoom: CGFloat = 4
    /// Inner corners follow the card's (radius 16 minus the inset), so the shapes nest: the glyph tile
    /// (inset 11) and the button (inset 10).
    static let tileRadius: CGFloat = 5
    static let buttonRadius: CGFloat = 6

    static func layout(_ style: HomeActionCardStyle, width: CGFloat) -> Layout {
        switch style {
        case .card:
            let w = max(200, min(cardWidth, width))
            let card = CGRect(x: 0, y: shadowRoom, width: w, height: cardHeight)
            let button = CGRect(x: card.maxX - 10 - 72, y: card.midY - 15, width: 72, height: 30)
            return Layout(card: card, button: button, radius: 16, size: CGSize(width: width, height: cardHeight + 2 * shadowRoom))
        case .button:
            let w = max(180, min(buttonWidth, width))
            let card = CGRect(x: 0, y: shadowRoom, width: w, height: buttonHeight)
            return Layout(card: card, button: card, radius: 12, size: CGSize(width: width, height: buttonHeight + 2 * shadowRoom))
        }
    }

    // MARK: TranscriptCustomRowProvider

    var kind: String { Self.kind }
    var measuresOffMain: Bool { true }
    var drawsRow: Bool { true }
    func layout(for part: CustomPart) -> CustomRowLayout { .fullWidth }
    func makeView() -> CustomRowPlatformView { CustomRowPlatformView() }
    func configure(_ view: CustomRowPlatformView, part: CustomPart, context: CustomRowContext) {}
    func plainText(_ part: CustomPart) -> String? { Self.payload(part).map(Self.plain) }

    func measure(_ part: CustomPart, maxWidth: CGFloat) -> CGSize {
        Self.layout(Self.payload(part)?.style ?? .card, width: maxWidth).size
    }

    func drawRow(_ part: CustomPart, in ctx: CGContext, rect: CGRect, context: CustomRowDrawContext) {
        guard let card = Self.payload(part) else { return }
        draw(card, in: ctx, origin: rect.origin, width: rect.width, dark: context.isDark)
    }

    /// Draws `card` with its top-left at `origin` in a y-down context: the cached plate, then what the state
    /// changes. Any thread.
    func draw(_ card: HomeActionCard, in ctx: CGContext, origin: CGPoint, width: CGFloat, dark: Bool) {
        let l = Self.layout(card.style, width: width)
        // The transcript's own ink when it draws in this look; a gallery cell of the other look gets a plain one.
        let ink = Fixture.lightAppearance == !dark ? Fixture.incomingText : NSColor(white: dark ? 0.92 : 0.12, alpha: 1)
        let device = ctx.userSpaceToDeviceSpaceTransform
        let scale = CrashGuard.int(hypot(device.a, device.b).rounded(), in: 1...8)
        if let plate = plate(card, l, ink: ink, dark: dark, scale: scale) {
            ctx.saveGState()
            ctx.translateBy(x: origin.x, y: origin.y + l.size.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .none
            ctx.draw(plate, in: CGRect(origin: .zero, size: l.size))
            ctx.restoreGState()
        }
        let box = l.card.offsetBy(dx: origin.x, dy: origin.y)
        switch card.style {
        case .card:
            let button = l.button.offsetBy(dx: origin.x, dy: origin.y)
            if let p = Self.progress(card.state) { glass.fill(ctx, button, radius: Self.buttonRadius, fraction: p, dark: dark) }
            let textX = box.minX + 58, detailX = textX + (HomeGlass.statusDot(card.state.phase) == nil ? 0 : 10)
            let quiet = !card.state.isBusy && card.state.phase != .failed
            // Quiet: "tag · state". Working or failed: the state alone, so the percent or the reason shows.
            let detail = quiet ? [card.id, Self.status(card.state)].compactMap { $0 }.joined(separator: " \u{00B7} ")
                : Self.status(card.state, bytes: bytes) ?? ""
            let room = max(20, button.minX - 10 - detailX)
            Self.text(detail, font: Self.detailFont, color: ink.withAlphaComponent(0.6), x: detailX, baseline: box.minY + 42,
                      maxWidth: room, cut: quiet ? .middle : .end, in: ctx)
            let font = Self.buttonFont
            Self.text(Self.buttonTitle(card.state), font: font, color: ink, centerX: button.midX,
                      baseline: button.midY + (font.ascender + font.descender) / 2, maxWidth: button.width - 8, in: ctx)
        case .button:
            if let p = Self.progress(card.state) { glass.fill(ctx, box, radius: l.radius, fraction: p, dark: dark) }
            let titleFont = Self.titleFont
            let lead: String = switch card.state.phase {
            case .downloading: CmuxStrings.actionCardDownloading + " \(card.state.percent ?? 0)%"
            case .unknown, .absent, .installed: card.label.isEmpty ? CmuxStrings.actionCardOpen : card.label
            default: Self.status(card.state) ?? card.label
            }
            let x = box.minX + 38
            Self.text(lead, font: titleFont, color: ink, x: x, baseline: box.midY + (titleFont.ascender + titleFont.descender) / 2,
                      maxWidth: max(20, box.maxX - 12 - Self.trailingWidth(card, box) - 10 - x), cut: .end, in: ctx)
        }
    }

    /// The card's fixed part at its size, made once (glass, shadow, glyph, title, the button body).
    private func plate(_ card: HomeActionCard, _ l: Layout, ink: NSColor, dark: Bool, scale: Int) -> CGImage? {
        let rgb = ink.usingColorSpace(.sRGB) ?? ink
        func byte(_ v: CGFloat) -> Int { CrashGuard.int(v * 255, in: 0...255) }
        let glyph: String = switch (card.style, card.state.phase) {
        case (.card, .failed): "exclamationmark.triangle.fill"
        case (.card, _): "shippingbox.fill"
        case (.button, .ready): "arrow.up.forward.app" // the .fill form knocks its arrow out: a solid square in one colour
        case (.button, _): "play.fill"
        }
        let dot = switch card.state.phase { case .ready: 1; case .failed: 2; default: 0 }
        let key = PlateKey(style: card.style, width: CrashGuard.int((l.size.width * 2).rounded(), in: 0...100_000), dark: dark,
                           scale: scale, ink: byte(rgb.redComponent) << 24 | byte(rgb.greenComponent) << 16
                            | byte(rgb.blueComponent) << 8 | byte(rgb.alphaComponent),
                           title: card.style == .card ? Self.title(card) : card.pullRequest.map { "#\($0)" } ?? card.id,
                           glyph: glyph, dot: dot)
        if let cached = plates.withLock({ $0[key] }) { return cached }
        let px = (width: CrashGuard.int((l.size.width * CGFloat(scale)).rounded(.up), in: 0...16_384),
                  height: CrashGuard.int((l.size.height * CGFloat(scale)).rounded(.up), in: 0...16_384))
        guard px.width > 0, px.height > 0,
              let ctx = CGContext(data: nil, width: px.width, height: px.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        // y-down points, like the row bitmap.
        ctx.translateBy(x: 0, y: CGFloat(px.height))
        ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        let box = l.card
        glass.panel(ctx, box, radius: l.radius, dark: dark)
        switch card.style {
        case .card:
            let tile = CGRect(x: box.minX + 11, y: box.midY - 18, width: 36, height: 36)
            glass.tile(ctx, tile, radius: Self.tileRadius, dark: dark)
            glass.symbol(ctx, glyph, in: tile, pointSize: 15, color: ink.withAlphaComponent(0.9))
            let textX = tile.maxX + 11
            Self.text(key.title, font: Self.titleFont, color: ink, x: textX, baseline: box.minY + 25,
                      maxWidth: max(20, l.button.minX - 10 - textX), cut: .end, in: ctx)
            if let color = HomeGlass.statusDot(card.state.phase) {
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: CGRect(x: textX, y: box.minY + 37.5, width: 6, height: 6))
            }
            glass.button(ctx, l.button, radius: Self.buttonRadius, dark: dark, progress: nil)
        case .button:
            // A triangle's mass sits left of its box: one point right looks centred.
            let nudge: CGFloat = glyph == "play.fill" ? 1 : 0
            glass.symbol(ctx, glyph, in: CGRect(x: box.minX + 12 + nudge, y: box.midY - 9, width: 18, height: 18), pointSize: 13, color: ink)
            let font = Self.detailFont, w = Self.trailingWidth(card, box)
            Self.text(key.title, font: font, color: ink.withAlphaComponent(0.55), x: box.maxX - 12 - w,
                      baseline: box.midY + (Self.titleFont.ascender + Self.titleFont.descender) / 2, maxWidth: w, cut: .middle, in: ctx)
        }
        guard let image = ctx.makeImage() else { return nil }
        plates.withLock { if $0.count >= 64 { $0.removeAll() }; $0[key] = image }
        return image
    }

    private static var titleFont: NSFont { HomeFonts.system(ofSize: 13, weight: .semibold) }
    /// Digits of equal width: the percent and byte counts do not shift the line as they climb.
    private static let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let buttonFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)

    /// The Button look's trailing label width ("#74371", or the tag), at most 40% of the button.
    private static func trailingWidth(_ card: HomeActionCard, _ box: CGRect) -> CGFloat {
        min(TextDraw.width(card.pullRequest.map { "#\($0)" } ?? card.id, font: detailFont), box.width * 0.4)
    }

    /// One line of text in a y-down context, cut to `maxWidth` with an ellipsis in one pass (one line build,
    /// plus one more only when it does not fit). Centred on `centerX` when given, else from `x`.
    private static func text(_ s: String, font: NSFont, color: NSColor, x: CGFloat = 0, centerX: CGFloat? = nil, baseline: CGFloat,
                             maxWidth: CGFloat, cut: CTLineTruncationType = .end, in ctx: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attributes))
        var width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if width > maxWidth {
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attributes))
            if let cutLine = CTLineCreateTruncatedLine(line, Double(maxWidth), cut, token) {
                line = cutLine
                width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }
        }
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: centerX.map { $0 - width / 2 } ?? x, y: baseline)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    /// The button's fill fraction while a download or prepare runs.
    static func progress(_ s: HomeActionCardState) -> CGFloat? {
        switch s.phase {
        case .downloading: return CGFloat(min(100, max(0, s.percent ?? 0))) / 100
        case .preparing: return 1
        default: return nil
        }
    }
}

/// The glass the action cards draw with: Core Graphics, any thread. Its gradients and glyph bitmaps are made
/// once per instance (the provider owns one; the gallery its own).
final class HomeGlass: @unchecked Sendable {
    static func path(_ r: CGRect, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// The card body: soft shadow, translucent fill, a top sheen, and the specular rim.
    func panel(_ ctx: CGContext, _ r: CGRect, radius: CGFloat, dark: Bool) {
        let shape = Self.path(r, radius)
        ctx.saveGState()
        // Light: a soft shadow lifts the glass. Dark: a shadow does not show on a dark page; the rim's ring outlines it.
        if !dark { ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 8, color: NSColor.black.withAlphaComponent(0.14).cgColor) }
        ctx.addPath(shape)
        ctx.setFillColor((dark ? NSColor(white: 0.16, alpha: 0.72) : NSColor(white: 1, alpha: 0.72)).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        sheen(ctx, shape, r, top: dark ? 0.10 : 0.35, bottom: 0)
        rim(ctx, shape, r, radius: radius, top: dark ? 0.34 : 0.95, bottom: dark ? 0.08 : 0.35, outline: dark ? 0.10 : 0.08, dark: dark)
    }

    /// A small glass square inside a card (the glyph tile).
    func tile(_ ctx: CGContext, _ r: CGRect, radius: CGFloat, dark: Bool) {
        let shape = Self.path(r, radius)
        ctx.addPath(shape)
        ctx.setFillColor((dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.04)).cgColor)
        ctx.fillPath()
        sheen(ctx, shape, r, top: dark ? 0.12 : 0.5, bottom: 0)
        rim(ctx, shape, r, radius: radius, top: dark ? 0.30 : 0.9, bottom: dark ? 0.04 : 0.2, outline: dark ? 0.06 : 0.07, dark: dark)
    }

    /// A glass button; `progress` fills it from the leading edge.
    func button(_ ctx: CGContext, _ r: CGRect, radius: CGFloat, dark: Bool, progress: CGFloat?) {
        let shape = Self.path(r, radius)
        ctx.addPath(shape)
        ctx.setFillColor((dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 1, alpha: 0.85)).cgColor)
        ctx.fillPath()
        if let progress { fill(ctx, r, radius: radius, fraction: progress, dark: dark) }
        sheen(ctx, shape, r, top: dark ? 0.16 : 0.6, bottom: 0)
        rim(ctx, shape, r, radius: radius, top: dark ? 0.42 : 1, bottom: dark ? 0.06 : 0.3, outline: dark ? 0.10 : 0.12, dark: dark)
    }

    /// The progress fill: a brighter glass up to `fraction`, with a lit leading edge.
    func fill(_ ctx: CGContext, _ r: CGRect, radius: CGFloat, fraction: CGFloat, dark: Bool) {
        let f = min(1, max(0, fraction))
        guard f > 0 else { return }
        ctx.saveGState()
        ctx.addPath(Self.path(r, radius))
        ctx.clip()
        let done = CGRect(x: r.minX, y: r.minY, width: (r.width * f).rounded(), height: r.height)
        ctx.setFillColor((dark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.07)).cgColor)
        ctx.fill(done)
        if f < 1 {
            ctx.setFillColor((dark ? NSColor(white: 1, alpha: 0.45) : NSColor(white: 0, alpha: 0.18)).cgColor)
            ctx.fill(CGRect(x: done.maxX - 1, y: r.minY, width: 1, height: r.height))
        }
        ctx.restoreGState()
    }

    /// A vertical white wash inside `shape`, strongest at the top (light from above).
    func sheen(_ ctx: CGContext, _ shape: CGPath, _ r: CGRect, top: CGFloat, bottom: CGFloat) {
        guard let g = gradient(top: top, bottom: bottom) else { return }
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.drawLinearGradient(g, start: CGPoint(x: r.midX, y: r.minY), end: CGPoint(x: r.midX, y: r.minY + r.height * 0.6), options: [])
        ctx.restoreGState()
    }

    /// The rim: a hairline outline (dark on a light page, light on a dark one, where it stands in for the shadow), and a lit inner edge that is
    /// brightest along the top and fades down the sides (the glass's specular highlight).
    func rim(_ ctx: CGContext, _ shape: CGPath, _ r: CGRect, radius: CGFloat, top: CGFloat, bottom: CGFloat, outline: CGFloat, dark: Bool) {
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.setStrokeColor(NSColor(white: dark ? 1 : 0, alpha: outline).cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokePath()
        ctx.restoreGState()
        guard let g = gradient(top: top, bottom: bottom) else { return }
        let inner = r.insetBy(dx: 0.75, dy: 0.75)
        ctx.saveGState()
        ctx.addPath(Self.path(inner, max(0, radius - 0.75)))
        ctx.setLineWidth(1)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(g, start: CGPoint(x: r.midX, y: r.minY), end: CGPoint(x: r.midX, y: r.maxY), options: [])
        ctx.restoreGState()
    }

    // Lock carve-out: gradients and symbol bitmaps are made once and read from the row bitmap threads.
    private let gradients = OSAllocatedUnfairLock<[Int: CGGradient]>(initialState: [:])

    func gradient(top: CGFloat, bottom: CGFloat) -> CGGradient? {
        let key = CrashGuard.int(top * 1000, in: 0...1000) &* 4096 &+ CrashGuard.int(bottom * 1000, in: 0...1000)
        if let g = gradients.withLock({ $0[key] }) { return g }
        let colors = [NSColor(white: 1, alpha: top).cgColor, NSColor(white: 1, alpha: bottom).cgColor] as CFArray
        guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) else { return nil }
        gradients.withLock { $0[key] = g }
        return g
    }

    /// The state's dot: green when opened, red when failed, none otherwise (quiet by default).
    static func statusDot(_ phase: HomeActionCardState.Phase) -> NSColor? {
        switch phase {
        case .ready: return .systemGreen
        case .failed: return .systemRed
        default: return nil
        }
    }

    private struct SymbolKey: Hashable { var name: String; var size: Int; var color: Int; var scale: Int }
    private let symbols = OSAllocatedUnfairLock<[SymbolKey: CGImage]>(initialState: [:])

    /// Draws SF Symbol `name` centred in `r` in a y-down context; the bitmap is made once per size,
    /// colour and device scale.
    func symbol(_ ctx: CGContext, _ name: String, in r: CGRect, pointSize: CGFloat, color: NSColor) {
        let device = ctx.userSpaceToDeviceSpaceTransform
        let scale = CrashGuard.int(hypot(device.a, device.b).rounded(), in: 1...8)
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func byte(_ v: CGFloat) -> Int { CrashGuard.int(v * 255, in: 0...255) }
        let key = SymbolKey(name: name, size: CrashGuard.int(pointSize * 10, in: 1...2000), color: byte(rgb.redComponent) << 24
                            | byte(rgb.greenComponent) << 16 | byte(rgb.blueComponent) << 8 | byte(rgb.alphaComponent), scale: scale)
        let image: CGImage
        if let cached = symbols.withLock({ $0[key] }) {
            image = cached
        } else {
            guard let made = Self.render(name, pointSize: pointSize, color: rgb, scale: CGFloat(scale)) else { return }
            symbols.withLock { if $0.count > 256 { $0.removeAll() }; $0[key] = made }
            image = made
        }
        let w = CGFloat(image.width) / CGFloat(scale), h = CGFloat(image.height) / CGFloat(scale)
        let frame = CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
        ctx.saveGState()
        ctx.translateBy(x: frame.minX, y: frame.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: frame.size))
        ctx.restoreGState()
    }

    private static func render(_ name: String, pointSize: CGFloat, color: NSColor, scale: CGFloat) -> CGImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        let size = symbol.size
        let px = (width: CrashGuard.int((size.width * scale).rounded(.up), in: 0...4096),
                  height: CrashGuard.int((size.height * scale).rounded(.up), in: 0...4096))
        guard px.width > 0, px.height > 0,
              let ctx = CGContext(data: nil, width: px.width, height: px.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        symbol.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}
