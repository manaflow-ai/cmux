import Metal
import simd

/// Apple's continuous corner (`CALayer.cornerCurve = .continuous`) as a signed distance field of unit radius, which
/// the shader's `continuous_distance` samples in a corner's square and scales by the radius. Made once per process on
/// the CPU (`field`) and uploaded once per renderer, and only by a renderer that draws a continuous corner: the list's
/// other shapes bind a 1x1 texture in its place.
///
/// The corner: it starts `extent` radii along each edge from the corner and is three cubics, here for the top-right
/// corner in (a, b), a measured in from the vertical edge and b down from the horizontal one, in radii.
///
/// A corner that does not fit (`extent` radii past half the shorter side): Core Animation keeps the radius (clamped to
/// half the shorter side, as for circular corners) and draws a shape that eases from the continuous corner toward a
/// circular one, a capsule when the radius is half the side (an unread badge's pill draws as the circular capsule
/// does). Its exact curve there is not published; the shader blends the two distances by how far the corner is from
/// fitting (all continuous at `extent` r = half the side, all circular at r = half the side), which keeps both ends
/// exact and is smooth between. `ListCornerTests.continuousCornersMatchCoreAnimation` measures it against Core
/// Animation at radii on both sides of the fit.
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

    static let cubics: [[SIMD2<Double>]] = [
        [SIMD2(1.52866483, 0), SIMD2(1.08849296, 0), SIMD2(0.86840694, 0.02223259), SIMD2(0.63149399, 0.07491100)],
        [SIMD2(0.63149399, 0.07491100), SIMD2(0.37282383, 0.16905899), SIMD2(0.16905899, 0.37282383),
         SIMD2(0.07491100, 0.63149399)],
        [SIMD2(0.07491100, 0.63149399), SIMD2(0.02223259, 0.86840694), SIMD2(0, 1.08849296), SIMD2(0, 1.52866483)],
    ]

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

    /// Whether (a, b) is inside the shape: past the curve from the corner, or past `extent` along an edge and inside
    /// it. The curve runs monotonically (a falls as b rises), so the curve's a at the point's b decides.
    static func inside(_ p: SIMD2<Double>, outline: [SIMD2<Double>]) -> Bool {
        guard p.x > 0, p.y > 0 else { return false }
        if p.y >= extent || p.x >= extent { return true }
        for index in 1..<outline.count {
            let from = outline[index - 1], to = outline[index]
            guard p.y >= from.y, p.y <= to.y, to.y > from.y else { continue }
            let t = (p.y - from.y) / (to.y - from.y)
            return p.x > from.x + (to.x - from.x) * t
        }
        return true
    }

    /// The signed distance (radii, negative inside) of every texel, row by row, texel i at i * span / (side - 1).
    static let field: [UInt16] = {
        let path = ListContinuousCorner.outline()
        var values = [UInt16](repeating: 0, count: side * side)
        for row in 0..<side {
            for column in 0..<side {
                let p = SIMD2(Double(column), Double(row)) * (span / Double(side - 1))
                var nearest = Double.infinity
                for index in 1..<path.count {
                    let a = path[index - 1], b = path[index]
                    let ab = b - a
                    let t = max(0, min(1, simd_dot(p - a, ab) / max(1e-12, simd_dot(ab, ab))))
                    nearest = min(nearest, simd_length(p - (a + ab * t)))
                }
                let signed = ListContinuousCorner.inside(p, outline: path) ? -nearest : nearest
                let unit = max(0, min(1, (signed + range) / (2 * range)))
                values[row * side + column] = UInt16((unit * 65_535).rounded())
            }
        }
        return values
    }()

    /// The field as a texture on `device` (`.r16Unorm`, read with linear filtering).
    static func texture(_ device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm, width: side, height: side,
                                                                  mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        field.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: base,
                            bytesPerRow: side * 2)
        }
        return texture
    }

    /// The texture bound when no continuous corner is drawn.
    static func placeholder(_ device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm, width: 1, height: 1,
                                                                  mipmapped: false)
        descriptor.usage = .shaderRead
        return device.makeTexture(descriptor: descriptor)
    }
}
