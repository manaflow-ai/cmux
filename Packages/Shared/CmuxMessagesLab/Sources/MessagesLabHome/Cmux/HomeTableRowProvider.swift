import AppKit
import CoreGraphics
import CoreText
import Foundation
import os

/// cmux: a reply's pipe table as a card at the chat's full width (Leo 2026-10-20), a drawn custom
/// row (CustomRows.swift, `.fullWidth`) like the Mermaid bubbles (``HomeDiagramRowProvider``).
/// `HomeMapping.parts` cuts an agent's text at its tables (``HomeTableSplitter``): an assignment
/// table becomes a plan card (``HomePlanRowProvider``), any other a table card with real column
/// widths. Copy and VoiceOver read the table's Markdown as written.
final class HomeTableRowProvider: TranscriptCustomRowProvider {
    static let kind = "cmux.table"

    struct Payload: Codable, Hashable {
        var raw: String
        var table: HomeTable
    }

    /// The registered provider (nil: tables stay text).
    static var installed: HomeTableRowProvider? { CustomRows.provider(kind) as? HomeTableRowProvider }

    /// Registers the table and plan providers once per process.
    static func install() {
        if installed == nil { CustomRows.register(HomeTableRowProvider()) }
        if HomePlanRowProvider.installed == nil { CustomRows.register(HomePlanRowProvider()) }
    }

    /// The card for a table: a plan card for an assignment list, else a table card.
    static func part(_ table: HomeTable, raw: String) -> Part? {
        if HomePlanRowProvider.installed != nil, let card = HomePlanCard(table),
           let custom = try? CustomPart(kind: HomePlanRowProvider.kind, version: HomeDiagramRowProvider.version(raw),
                                        value: HomePlanRowProvider.Payload(raw: raw, card: card)) {
            return .custom(custom)
        }
        // A picture's file arriving later is a new version of the card (it draws the thumbnail then).
        let pictures = (table.pictures ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1}")
            + (table.loading ?? [:]).keys.sorted().map { "\u{2}" + $0 }.joined()
        guard let custom = try? CustomPart(kind: kind, version: HomeDiagramRowProvider.version(raw + "\u{0}" + pictures),
                                           value: Payload(raw: raw, table: table))
        else { return nil }
        return .custom(custom)
    }

    static func payload(_ part: CustomPart) -> Payload? { part.decode(Payload.self) }

    /// The source of the loaded picture at `point` (in the card's body, top-left origin) of a card `width`
    /// wide; nil off a picture or on one still loading.
    static func picture(_ part: CustomPart, at point: CGPoint, width: CGFloat) -> String? {
        guard let payload = payload(part) else { return nil }
        let grid = HomeTableGrid(payload.table, available: width)
        return grid.pictureRects(at: grid.cardOrigin(.zero))
            .first { !$0.loading && $0.rect.insetBy(dx: -2, dy: -2).contains(point) }?.source
    }

    // MARK: TranscriptCustomRowProvider

    var kind: String { Self.kind }
    var measuresOffMain: Bool { true }
    var drawsRow: Bool { true }
    func layout(for part: CustomPart) -> CustomRowLayout { .fullWidth }
    func makeView() -> CustomRowPlatformView { CustomRowPlatformView() }
    func configure(_ view: CustomRowPlatformView, part: CustomPart, context: CustomRowContext) {}
    func plainText(_ part: CustomPart) -> String? { Self.payload(part)?.raw }

    func measure(_ part: CustomPart, maxWidth: CGFloat) -> CGSize {
        guard let payload = Self.payload(part) else { return CGSize(width: maxWidth, height: 24) }
        let grid = HomeTableGrid(payload.table, available: maxWidth)
        return CGSize(width: maxWidth, height: grid.height)
    }

    func drawRow(_ part: CustomPart, in ctx: CGContext, rect: CGRect, context: CustomRowDrawContext) {
        guard let payload = Self.payload(part) else { return }
        let grid = HomeTableGrid(payload.table, available: rect.width)
        grid.draw(ctx, at: grid.cardOrigin(rect.origin))
    }

    func tapped(_ part: CustomPart, ref: PartRef) -> Bool {
        guard let payload = Self.payload(part) else { return false }
        let cells = payload.table.rows.flatMap { $0 }.map { HomeTableCell(markdown: $0) }
        let links = cells.flatMap(\.links)
        // A picture opens full size (its file, in the app's viewer).
        let pictures = cells.flatMap(\.images).compactMap { image -> (String, URL)? in
            guard let thumbnail = payload.table.pictures?[image.source] else { return nil }
            // A path or web picture opens its original; an attachment its picture file.
            let original = HomeTablePictures.original(image.source) ?? URL(fileURLWithPath: thumbnail)
            return (CmuxStrings.tableOpenPicture(image.alt), original)
        }
        let items = pictures + links.map { (HomeCardLinks.title($0), $0) }
        guard !items.isEmpty else { return false }
        Task { @MainActor in HomeCardLinks.offer(items) }
        return true
    }
}

/// A table card's measured grid: column widths, row heights and each cell's text, laid out for one
/// width. Pure CoreText, any thread.
struct HomeTableGrid {
    /// The card's edge to its content (text, rules, pictures): the chat column's content inset, a bubble's.
    static let pad: CGFloat = HomeChatColumn.contentInset
    static let cellPadX: CGFloat = 8
    static let cellPadY: CGFloat = 6
    /// The card's edge to its first column: the column's own padding then lands its text on ``pad``.
    static let gutter: CGFloat = pad - cellPadX
    /// A column's natural width stops here (a long cell wraps instead of pushing the others out).
    static let maxNatural: CGFloat = 440

    /// A picture in a cell: at most this tall, as wide as its column lets it.
    static let pictureMaxHeight: CGFloat = 180
    /// A picture column's natural width.
    static let pictureWidth: CGFloat = 240

    let widths: [CGFloat]
    let heights: [CGFloat]
    let cells: [[NSAttributedString]]
    /// A picture in a cell: its thumbnail, or a skeleton of its size while it loads.
    struct Slot {
        var source: String
        /// The thumbnail; nil while it loads (a skeleton draws).
        var image: CGImage?
        /// The picture's pixel size (the thumbnail's, or the loading original's; ``skeletonPixels`` when unknown).
        var pixels: CGSize
        var loading: Bool { image == nil }
    }

    /// Where a cell's picture draws in the card, for clicks and the shimmer.
    struct PictureRect: Equatable {
        var source: String
        var rect: CGRect
        var loading: Bool
    }

    /// A loading picture of unknown size (a web picture) holds a 16:10 skeleton.
    static let skeletonPixels = CGSize(width: 1280, height: 800)

    /// Each cell's pictures (rows as `cells`), drawn over its text.
    let slots: [[[Slot]]]
    /// Each cell's thumbnails (rows as `cells`).
    var pictures: [[[CGImage]]] { slots.map { $0.map { $0.compactMap(\.image) } } }
    let alignments: [HomeTable.Alignment]
    let cardWidth: CGFloat
    /// The card's offset from the row's leading edge: a card narrower than the row sits centered in it
    /// (Leo 2026-11-22: "i dont know why we dont simply center tables in our agent chats."); a card as wide
    /// as the row (its columns share the row) and a Before|After card start at the edge.
    let lead: CGFloat
    /// The table's first header cell is empty (a matrix: row labels down the first column, names across the top).
    let hasEmptyCorner: Bool
    /// The large-pairs layout of a Before|After table (``HomeCompareLayout``); nil for a grid.
    let compare: HomeCompareLayout?
    var height: CGFloat { compare?.height ?? heights.reduce(0, +) + 2 * Self.pad }

    /// How a table card lays out a comparison table (``HomeCompareLayout/matches(_:)``).
    enum Style: Sendable {
        /// Large pairs, the default.
        case pairs
        /// The plain grid, one thumbnail per cell.
        case grid
    }

    init(_ table: HomeTable, available: CGFloat, style: Style = .pairs) {
        let parsed = ([table.header] + table.rows).map { $0.map { HomeTableCell(markdown: $0) } }
        // A picture with a file draws as a thumbnail; one without (not loaded yet, or not allowed) shows its alt text.
        let pictures = parsed.map { $0.map { cell in cell.images.compactMap { Self.slot($0, in: table) } } }
        let all = parsed.enumerated().map { r, row in
            row.map { cell in
                var cell = cell
                let missing = cell.images.filter { Self.slot($0, in: table) == nil }.map { "[\($0.alt.isEmpty ? "image" : $0.alt)]" }
                if !missing.isEmpty { cell.text = ([cell.text] + missing).filter { !$0.isEmpty }.joined(separator: " ") }
                return Self.attributed(cell, header: r == 0)
            }
        }
        let natural = (0..<table.columns).map { c in
            let text = min(Self.maxNatural, all.map { Self.lineWidth($0[c]) }.max() ?? 0)
            let picture = pictures.contains { !($0[checked: c] ?? []).isEmpty } ? Self.pictureWidth : 0
            return max(text, picture) + 2 * Self.cellPadX
        }
        let room = max(1, available - 2 * Self.gutter)
        let widths = HomeTableColumns.widths(natural: natural.map { $0.rounded(.up) }, available: room)
        self.widths = widths
        heights = zip(all, pictures).map { (row: [NSAttributedString], images: [[Slot]]) -> CGFloat in
            var tallest: CGFloat = 0
            for (c, (text, width)) in zip(row, widths).enumerated() {
                let inner = width - 2 * Self.cellPadX
                let shots = (images[checked: c] ?? []).reduce(CGFloat(0)) { $0 + Self.pictureSize(pixels: $1.pixels, width: inner).height + Self.cellPadY }
                let words = text.length > 0 ? Self.textHeight(text, width: inner) : 0
                tallest = max(tallest, shots + words, Self.textHeight(text, width: inner))
            }
            return tallest + 2 * Self.cellPadY
        }
        cells = all
        slots = pictures
        alignments = table.alignments
        hasEmptyCorner = table.columns > 1 && table.header[0].trimmingCharacters(in: .whitespaces).isEmpty
        compare = style == .pairs ? HomeCompareLayout(table, slots: pictures, available: available) : nil
        cardWidth = compare?.width ?? min(available, widths.reduce(0, +) + 2 * Self.gutter)
        lead = compare == nil ? max(0, ((available - cardWidth) / 2).rounded(.down)) : 0
    }

<<<<<<< Updated upstream
    /// Where the card draws in a row whose body starts at `body`: at the body's leading edge, the edge every other
    /// frame of the sender starts at, whatever the card's width (issue 66303, "it needs to be aligned left like all
    /// of the other chief messages"; a card narrower than the row was centered in it). A wide row's spare room
    /// stays on the trailing side, as a narrow text bubble's does.
    func cardOrigin(_ body: CGPoint) -> CGPoint { body }
=======
    /// Where the card draws in a row whose body starts at `body`: ``lead`` in from it.
    func cardOrigin(_ body: CGPoint) -> CGPoint { CGPoint(x: body.x + lead, y: body.y) }
>>>>>>> Stashed changes

    /// Where the rule under row `r` starts and ends (x) in a card drawn at `origin`. The header's rule leaves an
    /// empty corner cell blank, so it does not cross the row labels' column (the user, 2026-11-05: "top left has
    /// itnersect").
    func ruleSpan(below r: Int, at origin: CGPoint) -> ClosedRange<CGFloat> {
        let start = origin.x + Self.pad + (r == 0 && hasEmptyCorner ? (widths.first ?? 0) : 0)
        let end = origin.x + cardWidth - Self.pad
        return min(start, end)...end
    }

    func draw(_ ctx: CGContext, at origin: CGPoint) {
        if let compare { compare.draw(ctx, at: origin); return }
        let card = CGRect(x: origin.x, y: origin.y, width: cardWidth, height: height)
        HomeCardDraw.background(ctx, card)
        // Columns at their 56 pt floor can be wider than a very narrow chat: they stop at the card.
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: card.insetBy(dx: Self.gutter, dy: 0))
        var y = card.minY + Self.pad
        for (r, (row, rowHeight)) in zip(cells, heights).enumerated() {
            var x = card.minX + Self.gutter
            for (c, (text, width)) in zip(row, widths).enumerated() {
                var frame = CGRect(x: x + Self.cellPadX, y: y + Self.cellPadY, width: width - 2 * Self.cellPadX, height: rowHeight - 2 * Self.cellPadY)
                for slot in slots[checked: r]?[checked: c] ?? [] {
                    let size = Self.pictureSize(pixels: slot.pixels, width: frame.width)
                    let rect = CGRect(x: frame.minX, y: frame.minY, width: size.width, height: size.height)
                    if let image = slot.image { HomeCardDraw.picture(ctx, image, in: rect) } else { HomeCardDraw.skeleton(ctx, rect) }
                    frame.origin.y += size.height + Self.cellPadY
                    frame.size.height -= size.height + Self.cellPadY
                }
                HomeCardDraw.text(ctx, text, in: frame, alignment: alignments[checked: c] ?? .leading)
                x += width
            }
            y += rowHeight
            if r < cells.count - 1 {
                let span = ruleSpan(below: r, at: origin)
                HomeCardDraw.hairline(ctx, from: CGPoint(x: span.lowerBound, y: y), to: CGPoint(x: span.upperBound, y: y), strong: r == 0)
            }
        }
    }

    /// Each picture's frame in a card drawn at `origin` (as ``draw(_:at:)`` places it), with its source and
    /// whether it is still loading: the click finds its picture, the skeleton's shimmer its place.
    func pictureRects(at origin: CGPoint) -> [PictureRect] {
        if let compare { return compare.pictureRects(at: origin) }
        var out: [PictureRect] = []
        var y = origin.y + Self.pad
        for (r, rowHeight) in heights.enumerated() {
            var x = origin.x + Self.gutter
            for (c, width) in widths.enumerated() {
                var top = y + Self.cellPadY
                for slot in slots[checked: r]?[checked: c] ?? [] {
                    let size = Self.pictureSize(pixels: slot.pixels, width: width - 2 * Self.cellPadX)
                    out.append(PictureRect(source: slot.source, rect: CGRect(x: x + Self.cellPadX, y: top, width: size.width, height: size.height),
                                      loading: slot.loading))
                    top += size.height + Self.cellPadY
                }
                x += width
            }
            y += rowHeight
        }
        return out
    }

    /// The picture `image` names: its thumbnail from the table's resolved files, or a skeleton while it loads;
    /// nil when it has neither (its alt text shows).
    static func slot(_ image: HomeTableCell.Image, in table: HomeTable) -> Slot? {
        if let path = table.pictures?[image.source],
           let picture = HomeMarkdownPolicy.images.markdownImage(source: URL(fileURLWithPath: path).absoluteString, alt: image.alt) {
            return Slot(source: image.source, image: picture, pixels: CGSize(width: picture.width, height: picture.height))
        }
        guard let size = table.loading?[image.source] else { return nil }
        let pixels = size.count == 2 && size[0] > 0 && size[1] > 0 ? CGSize(width: size[0], height: size[1]) : skeletonPixels
        return Slot(source: image.source, image: nil, pixels: pixels)
    }

    /// A thumbnail's pixels for an original of `pixels`: at most ``HomeTablePictures/maxPixel`` on its long side,
    /// as ``HomeTablePictures`` makes it, so a skeleton is exactly as large as the thumbnail that replaces it.
    static func thumbnailPixels(_ pixels: CGSize) -> CGSize {
        let long = max(pixels.width, pixels.height), cap = CGFloat(HomeTablePictures.maxPixel)
        guard long > cap else { return pixels }
        return CGSize(width: (pixels.width * cap / long).rounded(), height: (pixels.height * cap / long).rounded())
    }

    /// ``pictureSize(_:width:)`` for a picture of `pixels` (its thumbnail's size).
    static func pictureSize(pixels: CGSize, width: CGFloat) -> CGSize {
        let thumb = thumbnailPixels(pixels)
        let w = thumb.width / 2, h = thumb.height / 2
        guard w > 0, h > 0 else { return .zero }
        let scale = min(1, max(1, width) / w, pictureMaxHeight / h)
        return CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
    }

    /// A thumbnail's size: the picture's aspect, at most `width` wide and ``pictureMaxHeight`` tall,
    /// never larger than its own points (a 2x screenshot at half its pixels).
    static func pictureSize(_ image: CGImage, width: CGFloat) -> CGSize {
        pictureSize(pixels: CGSize(width: image.width, height: image.height), width: width)
    }

    static func attributed(_ cell: HomeTableCell, header: Bool) -> NSAttributedString {
        let font = header ? HomeFonts.system(ofSize: 12, weight: .semibold) : Fixture.bodyFont
        let color = header ? Fixture.secondaryText : Fixture.incomingText
        let s = NSMutableAttributedString(string: cell.text, attributes: [.font: font, .foregroundColor: color])
        if !header {
            let bold = HomeFonts.system(ofSize: Fixture.bodyFont.pointSize, weight: .semibold)
            for range in cell.bold where NSMaxRange(range) <= s.length { s.addAttribute(.font, value: bold, range: range) }
        }
        return s
    }

    static func lineWidth(_ text: NSAttributedString) -> CGFloat {
        guard text.length > 0 else { return 0 }
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)).rounded(.up)
    }

    /// The height ``HomeCardDraw/text`` draws `text` in at `width`: the same lines, each rounded up.
    static func textHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return Fixture.bodyFont.pointSize + 4 }
        return HomeCardDraw.lines(text, width: width).reduce(0) { $0 + $1.height }
    }
}

/// The Chief's plan card: an assignment table as one row per step, its owner chip, what it builds,
/// a state pill (from the live ``ChiefPlan``, else the table's own words) and its pull requests.
final class HomePlanRowProvider: TranscriptCustomRowProvider {
    static let kind = "cmux.plan"

    struct Payload: Codable, Hashable {
        var raw: String
        var card: HomePlanCard
    }

    // Lock carve-out: the host publishes the plan on main; the row bitmaps read it off main.
    private static let live = OSAllocatedUnfairLock(initialState: ChiefPlan.empty)
    /// The Chief's live plan (the host copies its ``ChiefPlanBoard`` here): rows drawn after a change
    /// show the new states.
    static var plan: ChiefPlan {
        get { live.withLock { $0 } }
        set { live.withLock { $0 = newValue } }
    }

    static var installed: HomePlanRowProvider? { CustomRows.provider(kind) as? HomePlanRowProvider }
    static func payload(_ part: CustomPart) -> Payload? { part.decode(Payload.self) }

    var kind: String { Self.kind }
    var measuresOffMain: Bool { true }
    var drawsRow: Bool { true }
    func layout(for part: CustomPart) -> CustomRowLayout { .fullWidth }
    func makeView() -> CustomRowPlatformView { CustomRowPlatformView() }
    func configure(_ view: CustomRowPlatformView, part: CustomPart, context: CustomRowContext) {}
    func plainText(_ part: CustomPart) -> String? { Self.payload(part)?.raw }

    func measure(_ part: CustomPart, maxWidth: CGFloat) -> CGSize {
        guard let payload = Self.payload(part) else { return CGSize(width: maxWidth, height: 24) }
        return CGSize(width: maxWidth, height: HomePlanLayout(payload.card, states: payload.card.rows.map(\.written), width: maxWidth).height)
    }

    func drawRow(_ part: CustomPart, in ctx: CGContext, rect: CGRect, context: CustomRowDrawContext) {
        guard let payload = Self.payload(part) else { return }
        // Measured with the written states; the pill's width never changes a row's height.
        HomePlanLayout(payload.card, states: payload.card.states(in: Self.plan), width: rect.width).draw(ctx, at: rect.origin)
    }

    func tapped(_ part: CustomPart, ref: PartRef) -> Bool {
        guard let payload = Self.payload(part) else { return false }
        let plan = Self.plan
        var items: [(String, URL)] = []
        for row in payload.card.rows {
            if let owner = row.owner, let link = plan.step(owner: owner)?.ownerLink { items.append((CmuxStrings.planOpenOwner(owner), link)) }
            for pr in row.pullRequests {
                if let url = URL(string: pr) { items.append((HomeCardLinks.title(url), url)) }
            }
        }
        guard !items.isEmpty else { return false }
        Task { @MainActor in HomeCardLinks.offer(items) }
        return true
    }
}

/// A plan card laid out for one width. Pure CoreText, any thread.
struct HomePlanLayout {
    static let pad: CGFloat = HomeChatColumn.contentInset
    static let rowPadY: CGFloat = 8
    static let chipWidth: CGFloat = 54
    static let pillWidth: CGFloat = 104
    static let lineGap: CGFloat = 2

    struct Line {
        var owner: String?
        var title: NSAttributedString
        var detail: NSAttributedString?
        var titleHeight: CGFloat
        var detailHeight: CGFloat
        var state: ChiefPlanStep.State?
    }

    let header: NSAttributedString
    let lines: [Line]
    let width: CGFloat
    let textWidth: CGFloat
    var headerHeight: CGFloat { 18 }
    var height: CGFloat {
        2 * Self.pad + headerHeight + lines.reduce(0) { $0 + Self.rowHeight($1) }
    }

    static func rowHeight(_ line: Line) -> CGFloat {
        2 * rowPadY + max(18, line.titleHeight) + (line.detail == nil ? 0 : lineGap + line.detailHeight)
    }

    init(_ card: HomePlanCard, states: [ChiefPlanStep.State?], width: CGFloat) {
        self.width = width
        let textWidth = max(60, width - 2 * Self.pad - Self.chipWidth - Self.pillWidth - 16)
        self.textWidth = textWidth
        let active = states.compactMap { $0 }.filter(\.isActive).count
        header = NSAttributedString(string: CmuxStrings.planHeader(steps: card.rows.count, active: active),
                                    attributes: [.font: HomeFonts.system(ofSize: 12, weight: .semibold), .foregroundColor: Fixture.secondaryText])
        let small = HomeFonts.system(ofSize: 11)
        lines = card.rows.enumerated().map { i, row in
            let title = NSAttributedString(string: row.title, attributes: [.font: Fixture.bodyFont, .foregroundColor: Fixture.incomingText])
            var bits: [String] = []
            if let key = row.key { bits.append(key) }
            if let note = row.ownerNote { bits.append(note) }
            bits += row.pullRequests.compactMap { ChiefPlanPullRequest(link: $0).map { "#\($0.number)" } }
            let detail = bits.isEmpty ? nil : NSAttributedString(string: bits.joined(separator: " · "),
                                                                 attributes: [.font: small, .foregroundColor: Fixture.secondaryText])
            return Line(owner: row.owner, title: title, detail: detail,
                        titleHeight: HomeTableGrid.textHeight(title, width: textWidth),
                        detailHeight: detail.map { HomeTableGrid.textHeight($0, width: textWidth) } ?? 0,
                        state: states[checked: i] ?? nil)
        }
    }

    func draw(_ ctx: CGContext, at origin: CGPoint) {
        let card = CGRect(x: origin.x, y: origin.y, width: width, height: height)
        HomeCardDraw.background(ctx, card)
        var y = card.minY + Self.pad
        HomeCardDraw.text(ctx, header, in: CGRect(x: card.minX + Self.pad, y: y, width: card.width - 2 * Self.pad, height: headerHeight), alignment: .leading)
        y += headerHeight
        for (i, line) in lines.enumerated() {
            HomeCardDraw.hairline(ctx, from: CGPoint(x: card.minX + Self.pad, y: y), to: CGPoint(x: card.maxX - Self.pad, y: y), strong: i == 0)
            let top = y + Self.rowPadY
            if let owner = line.owner {
                HomeCardDraw.pill(ctx, owner, in: CGRect(x: card.minX + Self.pad, y: top, width: Self.chipWidth - 8, height: 18), trailing: false,
                                  fill: Fixture.incomingLink.withAlphaComponent(0.18), text: Fixture.incomingLink)
            }
            let x = card.minX + Self.pad + Self.chipWidth
            HomeCardDraw.text(ctx, line.title, in: CGRect(x: x, y: top, width: textWidth, height: line.titleHeight), alignment: .leading)
            if let detail = line.detail {
                HomeCardDraw.text(ctx, detail, in: CGRect(x: x, y: top + line.titleHeight + Self.lineGap, width: textWidth, height: line.detailHeight),
                                  alignment: .leading)
            }
            if let state = line.state {
                let tint = HomeCardDraw.tint(state)
                HomeCardDraw.pill(ctx, CmuxStrings.planState(state), in: CGRect(x: card.maxX - Self.pad - Self.pillWidth, y: top, width: Self.pillWidth, height: 18),
                                  trailing: true, fill: tint.withAlphaComponent(0.18), text: tint)
            }
            y += Self.rowHeight(line)
        }
    }
}

/// Drawing shared by the table and plan cards, in the row bitmap's y-down context. Any thread.
enum HomeCardDraw {
    static func background(_ ctx: CGContext, _ rect: CGRect) {
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: HomeChatColumn.radius, cornerHeight: HomeChatColumn.radius, transform: nil))
        ctx.setFillColor(Fixture.incoming.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    static func hairline(_ ctx: CGContext, from a: CGPoint, to b: CGPoint, strong: Bool) {
        ctx.saveGState()
        ctx.setStrokeColor(Fixture.secondaryText.withAlphaComponent(strong ? 0.45 : 0.22).cgColor)
        ctx.setLineWidth(strong ? 1 : 0.5)
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// A loading picture's place: a soft rounded block of its size (the row bitmap's still frame; Home lays a
    /// shimmer over it while it loads, ``HomeTableShimmer``).
    static func skeleton(_ ctx: CGContext, _ rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: pictureRadius, cornerHeight: pictureRadius, transform: nil))
        ctx.setFillColor(skeletonFill)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// A picture's corner in a card: concentric with the card's, one content inset inside it.
    static let pictureRadius: CGFloat = HomeChatColumn.nestedRadius(inset: HomeChatColumn.contentInset)

    /// The skeleton's fill: the secondary text colour, faint, so it reads on the light and dark cards alike.
    static var skeletonFill: CGColor { Fixture.secondaryText.withAlphaComponent(0.14).cgColor }

    /// `image` in `rect` (y down), with rounded corners and a hairline edge.
    static func picture(_ ctx: CGContext, _ image: CGImage, in rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.saveGState()
        let path = CGPath(roundedRect: rect, cornerWidth: pictureRadius, cornerHeight: pictureRadius, transform: nil)
        ctx.addPath(path)
        ctx.clip()
        // The row bitmap is y down: flip around the picture so it draws upright.
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(Fixture.secondaryText.withAlphaComponent(0.25).cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokePath()
        ctx.restoreGState()
    }

    struct Line {
        var line: CTLine
        var width: CGFloat
        var ascent: CGFloat
        var height: CGFloat
    }

    /// `text` wrapped at `width`: each line with its width, ascent and height (rounded up). Measure
    /// (``HomeTableGrid/textHeight(_:width:)``) and draw both use it, so a cell is as tall as it draws.
    static func lines(_ text: NSAttributedString, width: CGFloat) -> [Line] {
        guard text.length > 0 else { return [] }
        let setter = CTFramesetterCreateWithAttributedString(text)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0),
                                             CGPath(rect: CGRect(x: 0, y: 0, width: max(1, width), height: 100_000), transform: nil), nil)
        guard let lines = CTFrameGetLines(frame) as? [CTLine] else { return [] }
        return lines.map { line in
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            return Line(line: line, width: w, ascent: ascent, height: (ascent + descent + leading).rounded(.up))
        }
    }

    /// `text` wrapped into `rect` (top-left origin, y down).
    static func text(_ ctx: CGContext, _ text: NSAttributedString, in rect: CGRect, alignment: HomeTable.Alignment) {
        guard rect.width > 0 else { return }
        var y = rect.minY
        for line in lines(text, width: rect.width) {
            let x: CGFloat = switch alignment {
            case .leading: rect.minX
            case .center: rect.midX - line.width / 2
            case .trailing: rect.maxX - line.width
            }
            ctx.saveGState()
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: x, y: y + line.ascent)
            CTLineDraw(line.line, ctx)
            ctx.restoreGState()
            y += line.height
        }
    }

    /// A rounded label as wide as its text (at most `rect`), at `rect`'s trailing or leading edge.
    static func pill(_ ctx: CGContext, _ label: String, in rect: CGRect, trailing: Bool, fill: UIColor, text color: UIColor) {
        let font = HomeFonts.system(ofSize: 11, weight: .semibold)
        let s = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: color])
        let w = min(rect.width, HomeTableGrid.lineWidth(s) + 14)
        let pill = CGRect(x: trailing ? rect.maxX - w : rect.minX, y: rect.minY, width: w, height: rect.height)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil))
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        text(ctx, s, in: pill.insetBy(dx: 7, dy: 2), alignment: .center)
    }

    /// Fixed sRGB tints (a system colour's cgColor off the main thread can resolve to its light variant).
    static func tint(_ state: ChiefPlanStep.State) -> UIColor {
        switch state {
        case .working: UIColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1)
        case .needsInput: UIColor(srgbRed: 0.95, green: 0.72, blue: 0.05, alpha: 1)
        case .waitingOnCI: UIColor(srgbRed: 1, green: 0.58, blue: 0.04, alpha: 1)
        case .ciFailed, .failed: UIColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1)
        case .inReview: UIColor(srgbRed: 0.69, green: 0.38, blue: 0.95, alpha: 1)
        case .landed: UIColor(srgbRed: 0.2, green: 0.78, blue: 0.35, alpha: 1)
        case .done: UIColor(srgbRed: 0.56, green: 0.56, blue: 0.58, alpha: 1)
        }
    }
}

/// A click on a table or plan card: a menu of its links at the pointer (the row is drawn, so it has
/// no per-link hit areas). Main thread.
enum HomeCardLinks {
    static func title(_ url: URL) -> String {
        if let pr = ChiefPlanPullRequest(link: url.absoluteString) { return CmuxStrings.planOpenLink("#\(pr.number)") }
        return CmuxStrings.planOpenLink(url.host ?? url.absoluteString)
    }

    /// Shows the menu of `items` (without repeats) at the pointer.
    @MainActor static func offer(_ items: [(String, URL)]) {
        var seen = Set<URL>()
        let unique = items.filter { seen.insert($0.1).inserted }
        guard !unique.isEmpty else { return }
        let menu = NSMenu()
        for (title, url) in unique.prefix(24) {
            let item = NSMenuItem(title: title, action: #selector(HomeCardLinkTarget.open(_:)), keyEquivalent: "")
            item.target = HomeCardLinkTarget.shared
            item.representedObject = url
            menu.addItem(item)
        }
        _ = menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

@MainActor final class HomeCardLinkTarget: NSObject {
    static let shared = HomeCardLinkTarget()
    @objc func open(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }
}
