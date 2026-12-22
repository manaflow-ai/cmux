import CoreGraphics
import Metal
import QuartzCore
import simd

/// Apple's continuous corner (`CALayer.cornerCurve = .continuous`) as signed distance fields of unit radius, which the
/// shader's `continuous_distance` samples in a corner's square and scales by the radius. Made once per process on the
/// CPU (`field`) and uploaded once per renderer, and only by a renderer that draws a continuous corner: the list's
/// other shapes bind a 1-texel array in its place.
///
/// The shape is measured from Core Animation's own drawing (`measuredOutline`); the published three-cubic curve
/// (`cubics`) is the fallback when the measurement can't be made. The two agree where the corner fits (within 1e-4
/// radii, `ListCornerTests`); a corner that does not fit is the same curve cut off at the middle of the short side,
/// not a circular one, which the measurement gives directly.
///
/// A corner fits when it starts `extent` radii along its edges within half the shorter side. One that does not (an
/// unread badge's capsule, a short pill) is a different shape, and Core Animation's is not a circular one: each field
/// is a slice for one fit ratio k (half the shorter side over the radius) from 1 (a capsule) to `extent` (fits), and
/// the shader interpolates between the two nearest slices. `ListCornerTests.continuousCornersMatchCoreAnimation`
/// measures both against Core Animation.
enum ListContinuousCorner {
    /// How far along each edge the corner starts, in radii.
    static let extent = 1.52866483
    /// The texture's side in texels, and how many radii it spans from the corner (a little past `extent`, so the
    /// straight edges' distances are in it too). 96 texels over 1.6 radii: a texel is 1/60 of the radius, a third of a
    /// pixel for the 20-point corners the sidebar draws at 1x and less at 2x; the field is smooth, so linear filtering
    /// between texels is far below a coverage step.
    static let side = 96
    static let span = 1.6
    /// The field's values are distances in radii in `-range...range`, stored as 16-bit unsigned normalized
    /// (`(d + range) / (2 range)`): filterable on every Metal GPU, where a 32-bit float texture is not, and 1/16,384
    /// of a radius apart.
    static let range = 2.0
    /// The fit ratios the slices are measured at, evenly from 1 (a capsule) to `extent` (a corner that fits).
    static let slices = 8
    static func ratio(ofSlice slice: Int) -> Double { 1 + (extent - 1) * Double(slice) / Double(slices - 1) }

    /// The published approximation of the corner that fits (top-right corner in (a, b), a measured in from the vertical
    /// edge and b down from the horizontal one, in radii); the fallback when Core Animation's can't be measured.
    static let cubics: [[SIMD2<Double>]] = [
        [SIMD2(1.52866483, 0), SIMD2(1.08849296, 0), SIMD2(0.86840694, 0.02223259), SIMD2(0.63149399, 0.07491100)],
        [SIMD2(0.63149399, 0.07491100), SIMD2(0.37282383, 0.16905899), SIMD2(0.16905899, 0.37282383),
         SIMD2(0.07491100, 0.63149399)],
        [SIMD2(0.07491100, 0.63149399), SIMD2(0.02223259, 0.86840694), SIMD2(0, 1.08849296), SIMD2(0, 1.52866483)],
    ]

    /// Core Animation's corner at fit ratio `k`, measured from a layer it draws with a `radius`-pixel continuous corner,
    /// `2 k radius` pixels tall and 4 radii wide (so only its height limits the corner), white on black in an 8-bit gray
    /// bitmap: the shape is convex, so a row's uncovered width left of the middle is where the edge crosses that row
    /// (averaged over the row, which is exact to a fraction of a pixel where the edge is steep), and a column's
    /// uncovered height above the middle likewise where it is flat. The outline, in radii, runs from the far end of the
    /// horizontal edge to the vertical one, as `outline` does; nil when no bitmap could be made or nothing was drawn.
    static func measuredOutline(k: Double, radius: Int = 192) -> [SIMD2<Double>]? {
        let width = 4 * radius, height = max(2, Int((2 * k * Double(radius)).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        layer.backgroundColor = CGColor(gray: 1, alpha: 1)
        layer.cornerRadius = CGFloat(radius)
        layer.cornerCurve = .continuous
        layer.render(in: context)
        CATransaction.commit()
        guard let data = context.data else { return nil }
        let stride = context.bytesPerRow
        let bytes = data.bindMemory(to: UInt8.self, capacity: stride * height)
        func uncovered(_ x: Int, _ y: Int) -> Double { 1 - Double(bytes[y * stride + x]) / 255 }
        let halfWidth = width / 2, halfHeight = height / 2, scale = 1 / Double(radius)
        let rows = (0..<halfHeight).map { y in (0..<halfWidth).reduce(0.0) { $0 + uncovered($1, y) } }
        let columns = (0..<halfWidth).map { x in (0..<halfHeight).reduce(0.0) { $0 + uncovered(x, $1) } }
        guard rows.contains(where: { $0 > 0.5 }) else { return nil }
        var points: [SIMD2<Double>] = []
        for y in rows.indices where (y == 0 || abs(rows[y - 1] - rows[y]) <= 1) && (y + 1 == rows.count || abs(rows[y] - rows[y + 1]) <= 1) {
            points.append(SIMD2(rows[y], Double(y) + 0.5) * scale)
        }
        for x in columns.indices where (x == 0 || abs(columns[x - 1] - columns[x]) <= 1) && (x + 1 == columns.count || abs(columns[x] - columns[x + 1]) <= 1) {
            points.append(SIMD2(Double(x) + 0.5, columns[x]) * scale)
        }
        // Along the edge a falls as b rises: b - a orders the points from the horizontal edge's end to the vertical one's.
        points.sort { $0.y - $0.x < $1.y - $1.x }
        let every = max(1, points.count / 320)
        var outline = [SIMD2(span + 1, 0)]
        outline += points.enumerated().compactMap { $0.offset % every == 0 ? $0.element : nil }
        if let last = points.last, outline.last != last { outline.append(last) }
        outline.append(SIMD2(outline.last?.x ?? 0, span + 1))
        return outline
    }

    /// The corner's outline from the far end of the horizontal edge, along the curve, to the far end of the vertical
    /// one: `samples` points per cubic.
    static func outline(samples: Int = 64) -> [SIMD2<Double>] {
        var points = [SIMD2(span + 1, 0)]
        for cubic in cubics {
            for step in 0...samples {
                let t = Double(step) / Double(samples), u = 1 - t
                let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                points.append(cubic[0] * a + cubic[1] * b + cubic[2] * c + cubic[3] * d)
            }
        }
        points.append(SIMD2(0, span + 1))
        return points
    }

    /// Whether (a, b) is inside the shape: past the outline from the corner. The outline runs monotonically (a falls as
    /// b rises), so its a at the point's b decides; past its ends the edges are straight.
    static func inside(_ p: SIMD2<Double>, outline: [SIMD2<Double>]) -> Bool {
        guard p.x > 0, p.y > 0 else { return false }
        for index in 1..<outline.count {
            let from = outline[index - 1], to = outline[index]
            guard p.y >= from.y, p.y <= to.y, to.y > from.y else { continue }
            let t = (p.y - from.y) / (to.y - from.y)
            return p.x > from.x + (to.x - from.x) * t
        }
        return true
    }

    /// The signed distance (radii, negative inside) of every texel, slice by slice (`ratio(ofSlice:)`), row by row,
    /// texel i at i * span / (side - 1).
    static let field: [UInt16] = {
        let fallback = ListContinuousCorner.outline()
        return (0..<ListContinuousCorner.slices).flatMap { slice in
            ListContinuousCorner.distances(
                to: ListContinuousCorner.measuredOutline(k: ListContinuousCorner.ratio(ofSlice: slice)) ?? fallback)
        }
    }()

    static func distances(to path: [SIMD2<Double>]) -> [UInt16] {
        var values = [UInt16](repeating: 0, count: side * side)
        for row in 0..<side {
            for column in 0..<side {
                let p = SIMD2(Double(column), Double(row)) * (span / Double(side - 1))
                var nearest = Double.infinity
                for index in 1..<path.count {
                    let a = path[index - 1], b = path[index]
                    let ab = b - a
                    let t = max(0, min(1, simd_dot(p - a, ab) / max(1e-12, simd_dot(ab, ab))))
                    nearest = min(nearest, simd_length_squared(p - (a + ab * t)))
                }
                let signed = ListContinuousCorner.inside(p, outline: path) ? -nearest.squareRoot() : nearest.squareRoot()
                let unit = max(0, min(1, (signed + range) / (2 * range)))
                values[row * side + column] = UInt16((unit * 65_535).rounded())
            }
        }
        return values
    }

    /// The field as a texture on `device` (`.r16Unorm`, a 2D array of `slices`, read with linear filtering).
    static func texture(_ device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm, width: side, height: side,
                                                                  mipmapped: false)
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = slices
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        field.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for slice in 0..<slices {
                texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, slice: slice,
                                withBytes: base + slice * side * side * 2, bytesPerRow: side * 2, bytesPerImage: side * side * 2)
            }
        }
        return texture
    }

    /// The texture bound when no continuous corner is drawn.
    static func placeholder(_ device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm, width: 1, height: 1,
                                                                  mipmapped: false)
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = 1
        descriptor.usage = .shaderRead
        return device.makeTexture(descriptor: descriptor)
    }
}
