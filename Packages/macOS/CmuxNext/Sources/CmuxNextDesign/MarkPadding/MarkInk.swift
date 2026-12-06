import AppKit
import CmuxAgentBrands

/// What a padding rule knows about a mark: where its ink is and how much of it there is (Lawrence 2026-12-05 on the
/// agent marks: "problem for a lot of them is not enough padding; think from first principles").
///
/// The mark is drawn by ``AgentBrandRenderer`` into a ``grid`` x ``grid`` bitmap, so the measure is of the pixels the
/// app draws: the tile in the brand style, hidden paths left out of the mono style. Every value is in units of the
/// square the renderer fits the mark's view box into (0...1, y down), so a rule's answer does not depend on how much
/// padding the catalog's view box already holds.
nonisolated struct MarkInk: Equatable, Sendable {
    /// The ink's bounding box.
    var box: CGRect
    /// The ink's area (antialiased coverage summed).
    var area: CGFloat
    /// The area of the ink's convex hull: the silhouette a glance closes around the mark.
    var hull: CGFloat
    /// The ink's center of mass.
    var centroid: CGPoint
    /// The owner's crop (the art's source view box) in the same units; nil when it is not known.
    var crop: CGRect?
    /// One cell per grid cell, row 0 at the top: 1 where at least half the cell is ink.
    var mask: [UInt8]
    /// The mask's cells per side.
    var side: Int

    /// Cells per side of the measuring bitmap: 1/128 of a 16 pt slot is an eighth of a point.
    static let grid = 128

    /// The ink's longer side.
    var extent: CGFloat { max(box.width, box.height) }

    /// The square on the ink's longer side, centered on the ink: the tight crop a mark had before any padding.
    var square: CGRect {
        CGRect(x: box.midX - extent / 2, y: box.midY - extent / 2, width: extent, height: extent)
    }

    /// Measures coverage values (0...255), `side` x `side`, row 0 at the top. nil when nothing is ink.
    init?(coverage: [UInt8], side: Int, crop: CGRect? = nil) {
        guard side > 0, coverage.count == side * side else { return nil }
        var mask = [UInt8](repeating: 0, count: side * side)
        var total = 0.0, sumX = 0.0, sumY = 0.0
        var minCol = side, maxCol = -1, minRow = side, maxRow = -1
        var corners: [CGPoint] = []
        for row in 0..<side {
            var first = -1, last = -1
            for col in 0..<side {
                let value = coverage[row * side + col]
                guard value > 0 else { continue }
                let weight = Double(value) / 255
                total += weight
                sumX += weight * (Double(col) + 0.5)
                sumY += weight * (Double(row) + 0.5)
                guard value >= 128 else { continue }
                mask[row * side + col] = 1
                if first < 0 { first = col }
                last = col
            }
            guard first >= 0 else { continue }
            minCol = min(minCol, first)
            maxCol = max(maxCol, last)
            minRow = min(minRow, row)
            maxRow = max(maxRow, row)
            corners.append(CGPoint(x: first, y: row))
            corners.append(CGPoint(x: first, y: row + 1))
            corners.append(CGPoint(x: last + 1, y: row))
            corners.append(CGPoint(x: last + 1, y: row + 1))
        }
        guard maxCol >= 0, total > 0 else { return nil }
        let cells = CGFloat(side)
        box = CGRect(x: CGFloat(minCol) / cells, y: CGFloat(minRow) / cells,
                     width: CGFloat(maxCol + 1 - minCol) / cells, height: CGFloat(maxRow + 1 - minRow) / cells)
        area = CGFloat(total) / (cells * cells)
        hull = Self.hullArea(corners) / (cells * cells)
        centroid = CGPoint(x: CGFloat(sumX / total) / cells, y: CGFloat(sumY / total) / cells)
        self.crop = crop
        self.mask = mask
        self.side = side
    }

    /// Measures `spec` as the renderer draws it in `style`. `sourceBox` is the owner's crop in view-box units
    /// (`design/agent-icons/svg/<brand>.svg`'s view box): art past it is not ink (Hermes Agent's portrait).
    init?(spec: AgentBrandSpec, style: AgentBrandStyle, sourceBox: CGRect? = nil) {
        let side = Self.grid
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        // In the brand style a tile is the mark's box: the owner's crop is the glyph's, so it does not apply.
        let tiled = style == .brand && spec.tile != nil
        var crop: CGRect?
        if let sourceBox, !tiled {
            if let place = AgentBrandRenderer.transform(for: spec, in: square, style: style, flipped: false) {
                context.clip(to: sourceBox.applying(place))
            }
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            if let place = AgentBrandRenderer.transform(for: spec, in: unit, style: style, flipped: true) {
                crop = sourceBox.applying(place)
            }
        }
        AgentBrandRenderer.draw(spec, in: context, rect: square, style: style, dark: false,
                                monoColor: CGColor(gray: 0, alpha: 1), flipped: false)
        guard let data = context.data else { return nil }
        let rowBytes = context.bytesPerRow
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var coverage = [UInt8](repeating: 0, count: side * side)
        // The bitmap's first row is the picture's top row; alpha is each pixel's fourth byte.
        for row in 0..<side {
            for col in 0..<side {
                coverage[row * side + col] = bytes[row * rowBytes + col * 4 + 3]
            }
        }
        self.init(coverage: coverage, side: side, crop: crop)
    }

    /// The area of the convex hull of `points` (Andrew's monotone chain, then the shoelace sum).
    static func hullArea(_ points: [CGPoint]) -> CGFloat {
        let sorted = points.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        guard sorted.count > 2 else { return 0 }
        func cross(_ origin: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - origin.x) * (b.y - origin.y) - (a.y - origin.y) * (b.x - origin.x)
        }
        func chain(_ ordered: [CGPoint]) -> [CGPoint] {
            var kept: [CGPoint] = []
            for point in ordered {
                while kept.count >= 2, cross(kept[kept.count - 2], kept[kept.count - 1], point) <= 0 {
                    kept.removeLast()
                }
                kept.append(point)
            }
            kept.removeLast()
            return kept
        }
        let ring = chain(sorted) + chain(Array(sorted.reversed()))
        guard ring.count > 2 else { return 0 }
        var twice: CGFloat = 0
        for index in 0..<ring.count {
            let a = ring[index], b = ring[(index + 1) % ring.count]
            twice += a.x * b.y - a.y * b.x
        }
        return abs(twice) / 2
    }

    /// The side of the mark's low-pass silhouette under `placement`, as a share of the slot: the placed ink on a
    /// 64 x 64 grid over the slot, blurred by three box filters of `filter` cells (7 is a Gaussian of about 5.4% of
    /// the slot), the share of cells at ``footprintLevel`` or more, square-rooted. A thin ring closes into a disc,
    /// a hairline burst fades: what a glance at a small icon keeps.
    func footprint(_ placement: MarkPlacement, filter: Int = MarkInk.footprintFilter) -> CGFloat {
        let cells = Self.footprintGrid
        var field = [Float](repeating: 0, count: cells * cells)
        let step: CGFloat = 1 / CGFloat(cells)
        let half: CGFloat = 0.5
        for row in 0..<cells {
            // The cell's center in the slot, then in the mark's units.
            let y: CGFloat = (CGFloat(row) + half) * step
            let v: CGFloat = half + (y - half - placement.offset.y) / placement.scale
            guard v >= 0, v < 1 else { continue }
            let source = min(side - 1, Int(v * CGFloat(side))) * side
            for col in 0..<cells {
                let x: CGFloat = (CGFloat(col) + half) * step
                let u: CGFloat = half + (x - half - placement.offset.x) / placement.scale
                guard u >= 0, u < 1 else { continue }
                if mask[source + min(side - 1, Int(u * CGFloat(side)))] != 0 { field[row * cells + col] = 1 }
            }
        }
        // Each pass is a running sum along the rows, then along the columns.
        let reach = filter / 2
        let weight = 1 / Float(filter)
        var scratch = field
        for _ in 0..<3 {
            for row in 0..<cells {
                let start = row * cells
                var sum: Float = 0
                for near in 0...min(cells - 1, reach) { sum += field[start + near] }
                for col in 0..<cells {
                    scratch[start + col] = sum * weight
                    if col - reach >= 0 { sum -= field[start + col - reach] }
                    if col + reach + 1 < cells { sum += field[start + col + reach + 1] }
                }
            }
            for col in 0..<cells {
                var sum: Float = 0
                for near in 0...min(cells - 1, reach) { sum += scratch[near * cells + col] }
                for row in 0..<cells {
                    field[row * cells + col] = sum * weight
                    if row - reach >= 0 { sum -= scratch[(row - reach) * cells + col] }
                    if row + reach + 1 < cells { sum += scratch[(row + reach + 1) * cells + col] }
                }
            }
        }
        var inside = 0
        for value in field where value >= Self.footprintLevel - 0.0001 { inside += 1 }
        return (CGFloat(inside) / CGFloat(cells * cells)).squareRoot()
    }

    static let footprintGrid = 64
    static let footprintFilter = 7
    static let footprintLevel: Float = 0.35
}
