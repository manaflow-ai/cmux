#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// A long text row (LongText.swift) without a bubble-sized bitmap: the bubble is a
/// three-slice mask on the cell's fill layer, the text is tiles of 16 lines that
/// exist only near the viewport. shared/LONG-MESSAGES.md.
enum TiledBubble {
    static let linesPerTile = 16
    /// Glyph overflow above and below a tile's line slots (emoji, diacritics).
    static let overflow: CGFloat = 12
    static let emptyImage: CGImage? = WideBitmap.make(size: CGSize(width: 1, height: 1), scale: 1, opaque: false) { _ in }

    static func applies(_ spec: RowSpec) -> Bool { LongText.isLongRow(spec) }

    /// RowCell.configure for a long text row (inside the cell's transaction).
    static func configure(_ cell: RowCell, _ spec: RowSpec) {
        guard case let .part(p) = spec.kind, case let .text(t, _) = p.part else { return }
        let body = cell.tiled ?? TiledBody()
        cell.tiled = body
        body.attach(cell)
        body.set(spec: spec, row: p, layout: LongTextStore.shared.layout(t, width: spec.width, message: p.ref.messageId, markdown: p.markdownFormat), cell: cell)
        cell.bitmap.contents = emptyImage
        cell.bitmapCleared()
        cell.bitmap.isHidden = true
        body.update(cell)
    }

    /// Draw one tile: lines [chunk*16, chunk*16+16) of a block, unclipped, at their baselines.
    static func render(_ bl: BlockLayout, chunk: Int, outgoing: Bool, width: CGFloat, scale: CGFloat) -> CGImage? { // nil when allocation fails
        let lh = Fixture.lineHeight
        let size = CGSize(width: width, height: CGFloat(linesPerTile) * lh + 2 * overflow)
        // Any thread (tile queue, LongText scans): the drawing reads this tile's scale.
        return Fixture.withRenderScale(scale) {
            WideBitmap.make(size: size, scale: scale, opaque: false) { ctx in
                draw(bl, chunk: chunk, outgoing: outgoing, in: ctx, top: 0)
            }
        }
    }
    /// The tile's lines into `ctx`, the tile's top at y `top` (checks draw tiles and the whole in one context).
    static func draw(_ bl: BlockLayout, chunk: Int, outgoing: Bool, in ctx: CGContext, top: CGFloat) {
        if let md = bl.md {
            MarkdownLong.drawTile(md, lines: bl.lineCount, chunk: chunk, outgoing: outgoing, in: ctx, top: top)
            return
        }
        let lh = Fixture.lineHeight
        let attr = bl.attributed(outgoing: outgoing)
        let a = chunk * linesPerTile, b = min(bl.lines.count, a + linesPerTile)
        guard a >= 0, a < b else { return } // a negative chunk draws nothing
        for (j, line) in zip(a..<b, bl.lines.dropFirst(a)) where line.length > 0 { // no index math
            let l = CTLineCreateWithAttributedString(attr.attributedSubstring(from: line))
            ctx.saveGState()
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: Fixture.bubblePadX,
                                       y: top + overflow + (Fixture.textBaseline - Fixture.bubblePadY) + CGFloat(j - a) * lh)
            CTLineDraw(l, ctx)
            ctx.restoreGState()
        }
    }

    /// cmux (CMUX-2276): a long text row's lines drawn into one context, as its live cell shows them in tiles
    /// (`TiledBody.update`): folded, the first and last 40 lines with the "Show all N lines" band between them;
    /// expanded, every line and the "Show less" band. A copy of the row drawn once (`RowDraw.drawStatic`: the thread
    /// view's row) drew the balloon only. Only the lines under the context's clip and in `visible` (the rows a viewer
    /// can reach soon; nil: all) are drawn. A block not measured yet is not measured here (this runs in a canvas's draw,
    /// on main): it is asked of the measure queue (`require`, which skips one in flight), and the copy is drawn again on
    /// its publish (`MessagesWindowView.redrawThreadLongText`). A block measured but dropped from the shared cache is
    /// laid out again here: the lines in reach are few (a fold's 80, or about 4 spaces), and a later draw asks nothing
    /// (no draw and publish loop while the cache is full). As `TiledBody.update`, a block draws only its exact line count.
    /// The fold drawn is the one the row was sized for (`drawsFolded`).
    static func drawWhole(_ spec: RowSpec, row p: PartRow, body: CGRect, in ctx: CGContext, visible: ClosedRange<CGFloat>? = nil) {
        guard case let .text(t, _) = p.part else { return }
        let layout = LongTextStore.shared.layout(t, width: spec.width, message: p.ref.messageId, markdown: p.markdownFormat)
        guard layout.index.ready, layout.blockCount > 0 else { return }
        let lh = Fixture.lineHeight, textTop = body.minY + Fixture.bubblePadY
        let total = layout.totalLines
        let folded = drawsFolded(p, layout)
        // Segments as TiledBody.update: lines shown at a display offset, each in its clip (the live cell's layers).
        var segments: [(lines: Range<Int>, shift: CGFloat, clip: CGRect)] = [(0..<total, 0, body)]
        if folded {
            let headH = CGFloat(LongTextFold.headLines) * lh
            let tailFirst = LongTextFold.tailFirst(total) // never above total
            let tailTop = textTop + headH + LongTextFold.bandHeight
            segments = [(LongTextFold.head(total), 0, CGRect(x: body.minX, y: body.minY, width: body.width, height: textTop + headH - body.minY)),
                        (tailFirst..<total, CGFloat(LongTextFold.headLines - tailFirst) * lh + LongTextFold.bandHeight,
                         CGRect(x: body.minX, y: tailTop, width: body.width, height: max(0, body.maxY - tailTop)))]
        }
        var shown = ctx.boundingBoxOfClipPath
        if let visible { shown = shown.intersection(CGRect(x: shown.minX, y: visible.lowerBound, width: shown.width, height: visible.upperBound - visible.lowerBound)) }
        guard !shown.isNull, !shown.isEmpty else { return }
        let n = linesPerTile
        for seg in segments where !seg.lines.isEmpty {
            var unmeasured: [Int] = []
            func segLine(_ y: CGFloat) -> Int { CrashGuard.int(floor((y - seg.shift - textTop) / lh), in: CrashGuard.countRange) } // no trap on NaN
            let a = max(seg.lines.lowerBound, segLine(shown.minY - overflow)), b = min(seg.lines.upperBound, segLine(shown.maxY + overflow) + 1)
            guard a < b else { continue }
            ctx.saveGState()
            ctx.clip(to: seg.clip)
            var blk = layout.block(containingLine: a)
            while blk < layout.blockCount {
                let first = layout.firstLine(ofBlock: blk)
                if first >= b { break }
                guard layout.isExact(blk) else {
                    unmeasured.append(blk)
                    blk += 1
                    continue
                }
                let bl = layout.cachedBlockLayout(blk) ?? layout.blockLayout(blk)
                let count = min(bl.lineCount, layout.lines(ofBlock: blk))
                for c in 0..<((count + n - 1) / n) {
                    let line = first + c * n
                    guard line + n > a, line < b else { continue }
                    ctx.saveGState()
                    ctx.translateBy(x: body.minX, y: 0)
                    draw(bl, chunk: c, outgoing: p.outgoing, in: ctx, top: textTop + seg.shift + CGFloat(line) * lh - overflow)
                    ctx.restoreGState()
                }
                blk += 1
            }
            ctx.restoreGState()
            // Off main: this segment's unmeasured blocks (only those: a folded text's head and tail, not the lines between)
            // report their counts when measured, a publish that draws the copy again.
            if let lo = unmeasured.first, let hi = unmeasured.last { layout.require(blocks: lo..<(hi + 1)) }
        }
        // The band (it waits for the scan, as the live cell's: its label counts the lines).
        if let band = wholeBand(spec, row: p, body: body) {
            TiledBody.drawBand(band.folded ? LongTextFold.label(layout.index.hardLines) : LongTextFold.lessLabel, outgoing: p.outgoing,
                               in: ctx, at: band.rect.origin)
        }
    }

    /// cmux (CMUX-2276): the fold a copy of the row draws: the one its balloon was sized for (the row's size). The fold is
    /// one per message, and a pane whose rows were not derived again since a fold elsewhere still has the other size.
    static func drawsFolded(_ p: PartRow, _ layout: LongTextLayout) -> Bool {
        LongTextFold.isFoldable(layout) && abs(p.size.height - LongTextFold.size(layout, scale: Fixture.renderScale).height) < 0.5
    }

    /// cmux (CMUX-2276): where `drawWhole` draws the band, in the row's coordinates (as `body`): "Show all N lines" under
    /// a folded text's head (`folded`), "Show less" under an expanded one. nil: no band (no scan yet, or too short to fold).
    static func wholeBand(_ spec: RowSpec, row p: PartRow, body: CGRect) -> (rect: CGRect, folded: Bool)? {
        // (the copy's fold, `drawsFolded`)
        guard case let .text(t, _) = p.part else { return nil }
        let layout = LongTextStore.shared.layout(t, width: spec.width, message: p.ref.messageId, markdown: p.markdownFormat)
        guard layout.index.ready, layout.blockCount > 0 else { return nil }
        let lh = Fixture.lineHeight, textTop = body.minY + Fixture.bubblePadY
        if drawsFolded(p, layout) {
            return (CGRect(x: body.minX, y: textTop + CGFloat(LongTextFold.headLines) * lh, width: body.width, height: LongTextFold.bandHeight), true)
        }
        guard LongTextFold.isFoldable(layout) else { return nil }
        return (CGRect(x: body.minX, y: textTop + CGFloat(layout.totalLines) * lh, width: body.width, height: LongTextFold.bandHeight), false)
    }

    /// The cache key of tile `chunk` of block `b`.
    static func tileKey(_ layout: LongTextLayout, block b: Int, chunk: Int, outgoing: Bool, scale: CGFloat, palette: Int) -> TileCache.Key {
        let k = layout.key(b)
        return TileCache.Key(lineage: k.lineage, start: k.start, end: k.end, final: k.final, column: k.column, chunk: chunk,
                             outgoing: outgoing, scale: scale, palette: palette, md: k.md)
    }

    static let tileQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        q.name = "longtext.tiles"
        return q
    }()
}

/// Bubble outline as a three-slice image: top cap, a 1 px middle that stretches,
/// bottom cap with the tail. Pixel aligned; the body's sub-pixel x is baked in.
enum BubbleSlices {
    static let cap: CGFloat = 32, pad: CGFloat = 24, vpad: CGFloat = 8
    private static var cache: [String: CGImage] = [:]
    static func image(bodyWidth: CGFloat, phase: CGFloat, outgoing: Bool, tail: Bool, scale: CGFloat) -> CGImage? { // nil when allocation fails
        let k = "\(bodyWidth)|\(phase)|\(outgoing)|\(tail)|\(scale)"
        if let i = cache[k] { return i }
        if cache.count > 64 { cache.removeAll() }
        let w = (ceil((bodyWidth + 2 * pad + 1) * scale)) / scale
        let size = CGSize(width: w, height: 2 * cap + 2 * vpad)
        guard let img = WideBitmap.make(size: size, scale: scale, opaque: false, { ctx in
            UIColor.black.setFill()
            BubblePath.make(body: CGRect(x: pad + phase, y: vpad, width: bodyWidth, height: 2 * cap), outgoing: outgoing, tail: tail).fill()
        }) else { return nil }
        cache.updateValue(img, forKey: k) // dictionary write
        return img
    }
}

/// Live tile and measurement counters (bench evidence).
enum TiledStats {
    static var tilesMain = 0, tilesAsync = 0, tilesCancelled = 0
    /// Visible tiles without pixels at the end of a layout pass (text pop-in).
    static var blankVisible = 0
    static var liveTiles = 0, maxLiveTiles = 0
}

/// Rendered tiles, LRU by bytes (main thread).
final class TileCache {
    static let shared = TileCache()
    struct Key: Hashable {
        var lineage: Int; var start: Int; var end: Int; var final: Bool; var column: CGFloat
        var chunk: Int; var outgoing: Bool; var scale: CGFloat; var palette: Int
        var md: Bool = false
        var slot: Slot { Slot(lineage: lineage, start: start, chunk: chunk) }
    }
    struct Slot: Hashable { var lineage: Int; var start: Int; var chunk: Int }
    var budget: Int = {
        let a = ProcessInfo.processInfo.arguments
        let mb = a.firstIndex(of: "--tile-cache-mb").flatMap { a.dropFirst($0 + 1).first }.flatMap { Int.init($0) } ?? 48 // no index math
        return min(max(mb, 1), 1 << 20) << 20 // a huge value cannot overflow the shift
    }()
    private var map: [Key: (CGImage, Int, Int)] = [:]
    private var tick = 0
    private(set) var bytes = 0
    func get(_ k: Key) -> CGImage? {
        guard let e = map[k] else { return nil }
        tick += 1
        map.updateValue((e.0, e.1, tick), forKey: k) // dictionary write
        return e.0
    }
    func put(_ k: Key, _ img: CGImage) {
        if let old = map[k] { bytes -= old.1 }
        let b = img.bytesPerRow * img.height
        tick += 1
        map.updateValue((img, b, tick), forKey: k) // dictionary write
        bytes += b
        guard bytes > budget else { return }
        var freed: [CGImage] = []
        for (key, e) in map.sorted(by: { $0.value.2 < $1.value.2 }) {
            if bytes <= budget * 4 / 5 { break }
            map.removeValue(forKey: key) // dictionary write
            bytes -= e.1
            freed.append(e.0)
        }
        Reclaimer.release(freed)
    }
    var count: Int { map.count }
    func removeAll() { Reclaimer.release(map.values.map(\.0)); map.removeAll(); bytes = 0 }
}

/// The long-text layers of one RowCell.
final class TiledBody {
    let container = CALayer()
    let shape = CALayer()
    private var live: [TileCache.Key: CALayer] = [:]
    private var pool: [CALayer] = []
    private var pending: [TileCache.Key: Operation] = [:]
    /// Live tiles that show their slot's previous pixels until their own image arrives.
    private var stalePixels = Set<TileCache.Key>()
    private(set) var layout: LongTextLayout?
    private var row: PartRow?
    private var spec: RowSpec?
    private var body: CGRect = .zero
    private static let noActions: [String: CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                                                        "hidden": NSNull(), "frame": NSNull(), "contentsCenter": NSNull()]

    /// Folded (LongTextFold): head and tail lines in clipped regions, the band between.
    let headClip = CALayer(), tailClip = CALayer(), band = CALayer()
    /// Tapback badges (the row's top) and the failed mark (the bubble's middle): small bitmaps
    /// drawn with the row drawing code, only when their content changes.
    let badges = CALayer(), failedMark = CALayer()
    private var badgeKey = "", failedKey = ""
    private(set) var folded = false
    /// Expanded foldable message: the "Show less" band after the last line.
    private(set) var lessBand = false
    /// The "Show all N lines" band in cell coordinates (zero when not folded).
    private(set) var bandRect: CGRect = .zero
    private var bandKey = ""

    init() {
        for l in [container, shape, headClip, tailClip, band, badges, failedMark] { l.actions = TiledBody.noActions }
        // The container is the row (tiles never reach past it); it clips during an expansion.
        container.masksToBounds = true
        headClip.masksToBounds = true
        tailClip.masksToBounds = true
        container.addSublayer(headClip)
        container.addSublayer(tailClip)
        container.addSublayer(band)
        container.addSublayer(badges)
        container.addSublayer(failedMark)
    }

    var isActive: Bool { spec != nil }

    /// The store has a newer layout for this row's text (an off-main scan finished): take it
    /// without a row change.
    func refresh(_ cell: RowCell) {
        guard let spec, let row, case let .text(t, _) = row.part else { return }
        let l = LongTextStore.shared.layout(t, width: spec.width, message: row.ref.messageId, markdown: row.markdownFormat)
        guard l !== layout else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        set(spec: spec, row: row, layout: l, cell: cell)
        update(cell)
        CATransaction.commit()
    }
    /// Visible tiles without pixels now (bench).
    private var visibleKeys = Set<TileCache.Key>()
    var lastBlank: Int { spec == nil ? 0 : visibleKeys.reduce(0) { $0 + (live[$1]?.contents == nil ? 1 : 0) } }

    func attach(_ cell: RowCell) {
        if container.superlayer !== cell.contentView.layer {
            cell.contentView.layer.insertSublayer(container, above: cell.fillContainer)
        }
        container.isHidden = false
        if cell.fillContainer.mask !== shape { cell.fillContainer.mask = shape }
    }

    /// Back to a normal row (or into the pool): tiles return to the pool.
    func detach(_ cell: RowCell) {
        guard spec != nil || container.superlayer != nil else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (_, l) in live { l.contents = nil; l.isHidden = true; pool.append(l) }
        live.removeAll(); stalePixels.removeAll()
        for (_, op) in pending { op.cancel() }
        pending.removeAll()
        container.isHidden = true
        cell.fillContainer.mask = cell.fillMask
        cell.fillContainer.backgroundColor = nil
        cell.fillGradient.isHidden = false
        cell.bitmap.isHidden = false
        if let empty = TiledBubble.emptyImage, cell.bitmap.contents as AnyObject? === empty as AnyObject { cell.bitmap.contents = nil; cell.bitmapCleared() }
        CATransaction.commit()
        spec = nil; row = nil; layout = nil
    }

    func set(spec: RowSpec, row p: PartRow, layout: LongTextLayout, cell: RowCell) {
        self.spec = spec
        self.row = p
        self.layout = layout
        body = RowDraw.bodyRect(spec)
        let s = cell.renderScale
        let full = CGRect(x: 0, y: 0, width: spec.width, height: spec.height + 2 * RowDraw.margin)
        container.frame = full
        let fill = cell.fillContainer
        fill.isHidden = false
        fill.frame = full
        if p.outgoing {
            fill.backgroundColor = nil
            cell.fillGradient.isHidden = false
            RowCell.placeFill(cell.fillGradient, windowTop: cell.contentWindowY, width: spec.width, span: cell.fillSpan, reachBelow: cell.fillReachBelow)
        } else {
            cell.fillGradient.isHidden = true
            fill.backgroundColor = Fixture.incoming.cgColor
        }
        let outline = RowDraw.balloon(body, row: p, scale: s) // an outgoing text balloon is drawn inside its frame
        let x0 = floor((outline.minX - BubbleSlices.pad) * s) / s
        let phase = outline.minX - BubbleSlices.pad - x0
        if !cell.crispEdge, let m = SoftBalloon.mask(frame: body, row: p, scale: s) {
            // My long balloon has the soft edge of my other text balloons (macOS 27; cx-3cb soft-copies): the cell's
            // 3+ line mask image, its flat middle row stretched over the tiles' height.
            shape.contents = m.image
            shape.contentsScale = s
            shape.contentsCenter = m.center
            shape.frame = m.frame
        } else if let img = BubbleSlices.image(bodyWidth: outline.width, phase: phase, outgoing: p.outgoing, tail: p.tail, scale: s) {
            // (a slice image that could not be allocated leaves the bubble outline undrawn.)
            let ih = CGFloat(img.height) / s
            shape.contents = img
            shape.contentsScale = s
            // The middle pixel row stretches (the image is symmetric, so the flip does not matter).
            shape.contentsCenter = CGRect(x: 0, y: 0.5 - 0.5 / CGFloat(img.height), width: 1, height: 1 / CGFloat(img.height))
            shape.frame = CGRect(x: x0, y: outline.minY - BubbleSlices.vpad, width: CGFloat(img.width) / s,
                                 height: outline.height + ih - 2 * BubbleSlices.cap)
        } else {
            shape.contents = nil
        }
        container.contentsScale = s
        configureFold(p, layout: layout, scale: s)
        configureDecorations(p, spec: spec, scale: s)
    }

    private func configureDecorations(_ p: PartRow, spec: RowSpec, scale s: CGFloat) {
        // Badges reach 22 pt above the bubble (RowDraw.margin is 24): the row's top 48 pt.
        badges.isHidden = p.reactions.isEmpty
        if !p.reactions.isEmpty {
            let h = RowDraw.margin + 24
            badges.frame = CGRect(x: 0, y: 0, width: spec.width, height: h)
            let key = "\(p.reactions)|\(p.myReaction ?? -1)|\(p.outgoing)|\(body.minX)|\(body.width)|\(spec.width)|\(s)|\(Fixture.paletteGeneration)"
            if key != badgeKey {
                badgeKey = key
                Reclaimer.release(badges.contents)
                badges.contentsScale = s
                let b = body
                badges.contents = WideBitmap.make(size: badges.frame.size, scale: s, opaque: false) { ctx in
                    PartRenderer.drawReactions(ctx, p.reactions, mine: p.myReaction, body: b, outgoing: p.outgoing)
                }
            }
        }
        // The failed mark sits 14 pt beside the bubble's vertical middle (PartRenderer.draw).
        failedMark.isHidden = !p.failed
        if p.failed {
            let c = CGPoint(x: body.minX - 14, y: body.midY)
            failedMark.frame = CGRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20)
            let key = "\(s)|\(Fixture.paletteGeneration)"
            if key != failedKey {
                failedKey = key
                failedMark.contentsScale = s
                failedMark.contents = WideBitmap.make(size: CGSize(width: 20, height: 20), scale: s, opaque: false) { ctx in
                    UIColor(red: 1, green: 0.27, blue: 0.23, alpha: 1).setFill()
                    UIBezierPath(ovalIn: CGRect(x: 2, y: 2, width: 16, height: 16)).fill()
                    let f = HomeFonts.system(ofSize: 12, weight: .bold)
                    TextDraw.line("!", font: f, color: .white, x: 10 - TextDraw.width("!", font: f) / 2, baseline: 14.5, in: ctx)
                }
            }
        }
    }

    private func configureFold(_ p: PartRow, layout: LongTextLayout, scale s: CGFloat) {
        folded = LongTextFold.isFolded(p.ref.messageId, layout)
        lessBand = !folded && LongTextFold.isFoldable(layout)
        headClip.isHidden = !folded
        tailClip.isHidden = !folded
        // The band waits for the scan (its label counts the lines).
        band.isHidden = (!folded && !lessBand) || !layout.index.ready
        let lh = Fixture.lineHeight, textTop = body.minY + Fixture.bubblePadY
        if lessBand {
            bandRect = CGRect(x: body.minX, y: textTop + CGFloat(layout.totalLines) * lh, width: body.width, height: LongTextFold.bandHeight)
            band.frame = bandRect
            drawBand(LongTextFold.lessLabel, p, scale: s)
            return
        }
        guard folded else { bandRect = .zero; return }
        let headH = CGFloat(LongTextFold.headLines) * lh, tailH = CGFloat(LongTextFold.tailLines) * lh
        // cmux: clips end at their line slots. A tile holds 16 lines, so the head's last tile also
        // draws the hidden 41st line and the tail's first tile the line before the tail: 4 pt past
        // the slots showed their glyph tops and descenders behind the band (Lawrence 2026-10-21).
        // The body font's glyphs fit the 16 pt slot (baseline 13 pt down, descent about 3 pt).
        headClip.frame = CGRect(x: body.minX, y: body.minY, width: body.width, height: textTop + headH - body.minY)
        let tailTop = textTop + headH + LongTextFold.bandHeight
        tailClip.frame = CGRect(x: body.minX, y: tailTop, width: body.width, height: body.maxY - tailTop)
        bandRect = CGRect(x: body.minX, y: textTop + headH, width: body.width, height: LongTextFold.bandHeight)
        band.frame = bandRect
        drawBand(LongTextFold.label(layout.index.hardLines), p, scale: s)
    }

    /// Band bitmaps by label and look (a toggle swaps cached images).
    private static var bandImages: [String: CGImage] = [:]
    /// > 0 during a fold change: no tile is drawn on main in that frame (the queue does it).
    static var noMainTiles = 0

    /// The band's label as drawn ("Show all N lines" or "Show less"; accessibility reads it).
    private(set) var bandLabel = ""
    /// The band is on screen (folded, or the "Show less" band of an expanded message).
    var bandShown: Bool { !band.isHidden && (folded || lessBand) }
    private func drawBand(_ label: String, _ p: PartRow, scale s: CGFloat) {
        bandLabel = label
        let key = "\(label)|\(p.outgoing)|\(body.width)|\(s)|\(Fixture.paletteGeneration)"
        guard key != bandKey else { return }
        bandKey = key
        if let img = TiledBody.bandImages[key] { band.contentsScale = s; band.contents = img; return }
        defer { if let raw = band.contents, CFGetTypeID(raw as AnyObject) == CGImage.typeID { TiledBody.bandImages[key] = unsafeDowncast(raw as AnyObject, to: CGImage.self); if TiledBody.bandImages.count > 64 { TiledBody.bandImages.removeAll() } } }
        Reclaimer.release(band.contents)
        band.contentsScale = s
        band.contents = WideBitmap.make(size: bandRect.size, scale: s, opaque: false) { ctx in
            TiledBody.drawBand(label, outgoing: p.outgoing, in: ctx, at: .zero)
        }
    }

    /// The band's rule and label, the band's top left at `origin` (its layer's bitmap, and a copy of the row drawn whole:
    /// `TiledBubble.drawWhole`).
    static func drawBand(_ label: String, outgoing: Bool, in ctx: CGContext, at origin: CGPoint) {
        let lh = Fixture.lineHeight
        let font = HomeFonts.system(ofSize: Fixture.bodyFont.pointSize, weight: .semibold)
        let color = outgoing ? Fixture.outgoingText : Fixture.incomingLink // cmux: themed link tint
        let rule = (outgoing ? Fixture.outgoingText : Fixture.incomingText).withAlphaComponent(0.25)
        ctx.setFillColor(rule.cgColor)
        ctx.fill(CGRect(x: origin.x + Fixture.bubblePadX, y: origin.y + lh - 0.5, width: 18, height: 1))
        TextDraw.line(label, font: font, color: color, x: origin.x + Fixture.bubblePadX + 26, baseline: origin.y + lh + 4.5, in: ctx)
    }

    /// Tiles for the viewport plus one screen each way; measurement 3 screens each way.
    func update(_ cell: RowCell) {
        guard let layout, let row, let sv = cell.superview, layout.index.ready, layout.blockCount > 0 else {
            if layout?.index.ready == false { releaseAll() }
            return
        }
        let vis = sv.bounds
        let f = cell.frame
        let lo = vis.minY - f.minY, hi = vis.maxY - f.minY
        let lh = Fixture.lineHeight
        let textTop = body.minY + Fixture.bubblePadY
        let screen = max(vis.height, 300)
        let total = layout.totalLines
        if !folded {
            func line(_ y: CGFloat) -> Int { CrashGuard.int(floor((y - textTop) / lh), in: CrashGuard.countRange) } // no trap on NaN
            let wantA = max(0, line(lo - screen)), wantB = min(total, line(hi + screen) + 1)
            guard wantA < wantB else { releaseAll(); return }
            let screenLines = CrashGuard.int(screen / lh, in: CrashGuard.countRange)
            layout.require(lines: max(0, wantA - 2 * screenLines)..<min(total, wantB + 2 * screenLines))
        }

        let s = cell.renderScale, palette = Fixture.paletteGeneration
        let hint = LongTextLayout.TileHint(outgoing: row.outgoing, width: body.width, scale: s, palette: palette, box: PaletteScope.current)
        if layout.tileHint.map({ $0.outgoing != hint.outgoing || $0.width != hint.width || $0.scale != hint.scale || $0.palette != hint.palette }) ?? true {
            layout.tileHint = hint
        }
        // Segments: text lines shown at a display offset in a parent layer. Full: one. Folded:
        // the first 40 lines, and the last 40 lines moved up under the band (both clipped).
        var segments: [(lines: Range<Int>, shift: CGFloat, parent: CALayer)] = [(0..<total, 0, container)]
        if folded {
            let tailFirst = LongTextFold.tailFirst(total) // cmux: never above total
            segments = [(LongTextFold.head(total), 0, headClip),
                        (tailFirst..<total, CGFloat(LongTextFold.headLines - tailFirst) * lh + LongTextFold.bandHeight, tailClip)]
        }
        var wanted: [(TileCache.Key, CGRect, Bool, Int, CALayer)] = []
        let n = TiledBubble.linesPerTile
        for seg in segments where !seg.lines.isEmpty {
            func segLine(_ y: CGFloat) -> Int { CrashGuard.int(floor((y - seg.shift - textTop) / lh), in: CrashGuard.countRange) }
            let visA = max(seg.lines.lowerBound, segLine(lo)), visB = min(seg.lines.upperBound, segLine(hi) + 1)
            let wantA = max(seg.lines.lowerBound, segLine(lo - screen)), wantB = min(seg.lines.upperBound, segLine(hi + screen) + 1)
            guard wantA < wantB else { continue }
            if folded { layout.require(lines: max(0, wantA - 16)..<min(total, wantB + 16)) }
            let origin = seg.parent === container ? CGPoint.zero : seg.parent.frame.origin
            var b = layout.block(containingLine: wantA)
            while b < layout.blockCount {
                let first = layout.firstLine(ofBlock: b), count = layout.lines(ofBlock: b)
                if first >= wantB { break }
                let c0 = max(0, (wantA - first) / n), c1 = max(c0, (min(wantB, first + count) - 1 - first) / n)
                for c in c0...c1 where first + c * n < first + count {
                    let a = first + c * n
                    let k = TiledBubble.tileKey(layout, block: b, chunk: c, outgoing: row.outgoing, scale: s, palette: palette)
                    let r = CGRect(x: body.minX - origin.x, y: textTop + seg.shift + CGFloat(a) * lh - TiledBubble.overflow - origin.y,
                                   width: body.width, height: CGFloat(n) * lh + 2 * TiledBubble.overflow)
                    wanted.append((k, r, a < visB && a + min(n, count - c * n) > visA, b, seg.parent))
                }
                b += 1
            }
        }
        let wantedKeys = Set(wanted.map(\.0))
        // Tiles that left: back to the pool unless a newer key takes their slot (stale pixels stay until it renders).
        var stale: [TileCache.Slot: CALayer] = [:]
        for (k, l) in live where !wantedKeys.contains(k) {
            live.removeValue(forKey: k) // dictionary write
            stale[k.slot] = l
        }
        for (k, op) in pending where !wantedKeys.contains(k) { op.cancel(); pending.removeValue(forKey: k); /* dictionary write */ TiledStats.tilesCancelled += 1 }
        stalePixels.formIntersection(wantedKeys)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        var mainTiles = 0
        for (k, r, visible, blk, parent) in wanted {
            if let l = live[k] {
                if l.superlayer !== parent { parent.addSublayer(l) }
                if l.frame != r { l.frame = r }
                // Still the previous pixels of its slot: the cache (a published tail) or the queue replaces them.
                if stalePixels.contains(k) {
                    if let img = TileCache.shared.get(k) { l.contents = img; stalePixels.remove(k) }
                    else if !pending.keys.contains(k), layout.isExact(blk) { enqueue(k, layout: layout, block: blk, width: r.width, visible: visible) }
                }
                continue
            }
            let old = stale.removeValue(forKey: k.slot)
            let l = old ?? take()
            if l.superlayer !== parent { parent.addSublayer(l) }
            l.frame = r
            l.contentsScale = s
            live.updateValue(l, forKey: k) // dictionary write
            if let img = TileCache.shared.get(k) { l.contents = img; continue }
            // A slot that still shows its previous pixels keeps them until the replacement is drawn.
            // A streamed tail block that is not measured yet keeps its old tiles (its new lines are not
            // laid out: the publish brings the count and the tiles together).
            if old?.contents != nil { stalePixels.insert(k) } else { stalePixels.remove(k) }
            if LongText.offMainTail, old?.contents != nil, !layout.isExact(blk) { continue }
            // Visible and inside the per-frame draw budget (also in transactions: a message
            // that arrives must not cost a frame; the rest arrives from the tile queue).
            // Only when the block's line breaks are known: Core Text measurement never runs on main.
            // At most two tiles per frame on main (about 1.5 ms each): the rest come from the queue.
            // A slot that still shows its previous pixels (streaming tail, new width) waits for the queue.
            if visible, old?.contents == nil, mainTiles < (LongText.offMainTail ? 2 : 1), TiledBody.noMainTiles == 0, RowCell.mainDrawBudgetLeft(), let bl = layout.cachedBlockLayout(blk) {
                mainTiles += 1
                let t0 = CACurrentMediaTime()
                let img = TiledBubble.render(bl, chunk: k.chunk, outgoing: k.outgoing, width: r.width, scale: s)
                RowCell.mainDrawSpent += CACurrentMediaTime() - t0
                TiledStats.tilesMain += 1
                if let img { TileCache.shared.put(k, img) } // an unallocated tile stays blank
                l.contents = img
                continue
            }
            if !pending.keys.contains(k) { enqueue(k, layout: layout, block: blk, width: r.width, visible: visible) }
        }
        for (_, l) in stale { l.contents = nil; l.isHidden = true; pool.append(l) }
        CATransaction.commit()
        visibleKeys = Set(wanted.filter { $0.2 }.map(\.0))
        TiledStats.blankVisible += lastBlank
        TiledStats.liveTiles = live.count
        TiledStats.maxLiveTiles = max(TiledStats.maxLiveTiles, live.count)
    }

    private func take() -> CALayer {
        if let l = pool.popLast() { l.isHidden = false; return l }
        let l = CALayer()
        l.actions = TiledBody.noActions
        container.addSublayer(l)
        return l
    }

    private func releaseAll() {
        guard !live.isEmpty || !pending.isEmpty else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (_, l) in live { l.contents = nil; l.isHidden = true; pool.append(l) }
        CATransaction.commit()
        live.removeAll(); stalePixels.removeAll()
        for (_, op) in pending { op.cancel() }
        pending.removeAll()
    }

    private func enqueue(_ k: TileCache.Key, layout: LongTextLayout, block: Int, width: CGFloat, visible: Bool) {
        // cmux: the cell's palette goes with the job (a task local does not follow the queue).
        let box = PaletteScope.current
        let op = BlockOperation()
        op.queuePriority = visible ? .veryHigh : .normal
        op.addExecutionBlock { [weak op] in
            guard let op, !op.isCancelled else { return }
            let img = PaletteScope.with(box) {
                TiledBubble.render(layout.blockLayout(block), chunk: k.chunk, outgoing: k.outgoing, width: width, scale: k.scale)
            }
            DispatchQueue.main.async { [weak self] in
                TiledStats.tilesAsync += 1
                // A tile of an older palette is dropped; the key holds the scale (a view at another scale asks for its own).
                // cmux: the key holds the view's palette too; only an appearance or colour space change drops it.
                guard Fixture.generationIsLive(k.palette) else { return }
                if let img { TileCache.shared.put(k, img) } // an unallocated tile stays blank
                guard let self else { return }
                self.pending.removeValue(forKey: k)
                self.stalePixels.remove(k)
                if let l = self.live[k] {
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    l.contents = img
                    CATransaction.commit()
                }
            }
        }
        pending.updateValue(op, forKey: k) // dictionary write
        TiledBubble.tileQueue.addOperation(op)
    }
}
