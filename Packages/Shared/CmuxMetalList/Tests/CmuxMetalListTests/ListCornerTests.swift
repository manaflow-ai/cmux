@testable import CmuxMetalList
import CmuxMetalListCore
import CoreGraphics
import Foundation
import QuartzCore
import Testing

/// A presenter whose one row draws what `draw` adds, `height` points tall.
final class DrawingPresenter: ListRowPresenter {
    let height: CGFloat
    let draw: (inout ListDisplayBuilder) -> Void

    init(height: CGFloat, draw: @escaping (inout ListDisplayBuilder) -> Void) {
        (self.height, self.draw) = (height, draw)
    }

    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        draw(&builder)
        return height
    }
}

/// A surface holding one row of `presenter`'s, `width` points wide, on white, with no font smoothing.
@MainActor func drawingSurface(_ presenter: DrawingPresenter, width: CGFloat, scale: CGFloat,
                               offMain: Bool = false) throws -> ListSurface {
    let surface = try #require(ListSurface(presenter: presenter, motion: .none, scale: scale))
    surface.engine.backgroundLayout = false
    surface.fontSmoothing = false
    surface.backgroundColor = .white
    surface.engine.setViewport(width: width, height: Double(presenter.height), scale: scale)
    surface.engine.apply(ListSnapshot(sections: [ListSection(id: "s", rows: [ListRow(id: "row", content: 0)])]),
                         animated: false)
    surface.rendersOffMain = offMain
    return surface
}

/// A white sRGB bitmap `size` points at `scale` (the list's pixel layout, `pixels`).
func whiteContext(_ size: CGSize, scale: CGFloat) -> CGContext? {
    let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context
}

@Suite struct ListCornerTests {
    static let fill = ListColor(hex: 0x0A84FF)
    static let inset: CGFloat = 4

    /// Core Animation drawing a `size` layer filled with `fill`, `radius` corners of `curve`, `inset` points into a
    /// canvas (the shape is symmetric, so the layer's y-up space draws it as the list's y-down one).
    static func coreAnimation(_ size: CGSize, radius: CGFloat, curve: CALayerCornerCurve, scale: CGFloat) -> CGImage? {
        let canvas = CGSize(width: size.width + inset * 2, height: size.height + inset * 2)
        guard let context = whiteContext(canvas, scale: scale) else { return nil }
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: canvas)
        let shape = CALayer()
        shape.frame = CGRect(x: inset, y: inset, width: size.width, height: size.height)
        shape.backgroundColor = fill.cgColor
        shape.cornerRadius = radius
        shape.cornerCurve = curve
        root.addSublayer(shape)
        context.scaleBy(x: scale, y: scale)
        root.render(in: context)
        return context.makeImage()
    }

    @MainActor static func metal(_ size: CGSize, radius: CGFloat, curve: ListCornerCurve?, scale: CGFloat) throws -> (CGImage, ListSurface) {
        let presenter = DrawingPresenter(height: size.height + inset * 2) { b in
            let frame = CGRect(x: inset, y: inset, width: size.width, height: size.height)
            if let curve {
                b.rect(frame, fill: fill, radius: radius, curve: curve)
            } else {
                b.rect(frame, fill: fill, radius: radius)
            }
        }
        let surface = try drawingSurface(presenter, width: size.width + inset * 2, scale: scale)
        return (try #require(surface.renderImage(surface.engine.frame(at: 1))), surface)
    }

    /// Continuous corners draw the pixels Core Animation draws for `cornerCurve = .continuous`, at radii whose corner
    /// fits (1.528 r within half the shorter side) and at radii past that up to a capsule (r = half the height: an
    /// unread badge). Past the fit Core Animation's shape is not published: the shader bends the corner toward the
    /// circular one, all the way at a capsule, and this test measures how close that is.
    @MainActor @Test func continuousCornersMatchCoreAnimation() throws {
        let cases: [(CGSize, CGFloat)] = [
            (CGSize(width: 120, height: 40), 6), (CGSize(width: 120, height: 40), 8), (CGSize(width: 120, height: 40), 12),
            (CGSize(width: 120, height: 40), 16), (CGSize(width: 120, height: 40), 20), (CGSize(width: 22, height: 16), 8),
            (CGSize(width: 40, height: 40), 10), (CGSize(width: 200, height: 60), 18), (CGSize(width: 28, height: 18), 9),
        ]
        for scale in [CGFloat(2), 3] {
            let sanityCA = try #require(Self.coreAnimation(CGSize(width: 120, height: 40), radius: 12, curve: .continuous, scale: scale))
            let sanityCircular = try #require(Self.coreAnimation(CGSize(width: 120, height: 40), radius: 12, curve: .circular, scale: scale))
            let caCurves = diff(pixels(sanityCA), pixels(sanityCircular))
            print("METALCORNER-CA @\(Int(scale))x continuous-vs-circular max=\(caCurves.max) mean=\(caCurves.mean)")
            guard caCurves.max > 0 else {
                print("METALCORNER-CA @\(Int(scale))x render(in:) draws no continuous corner: nothing to compare")
                continue
            }
            for (size, radius) in cases {
                let reference = try #require(Self.coreAnimation(size, radius: radius, curve: .continuous, scale: scale))
                let (metal, _) = try Self.metal(size, radius: radius, curve: .continuous, scale: scale)
                let result = diff(pixels(metal), pixels(reference))
                let fits = ListContinuousCorner.extent * Double(radius) <= Double(min(size.width, size.height)) / 2
                let name = "corner-\(Int(size.width))x\(Int(size.height))-r\(Int(radius))@\(Int(scale))x"
                print("METALCORNER \(name) fits=\(fits) max=\(result.max) mean=\(result.mean) over32=\(result.over32)")
                if result.max > 32 {
                    writePNG(metal, "\(name)-metal.png")
                    writePNG(reference, "\(name)-reference.png")
                    printDifferenceMap(name, pixels(metal), pixels(reference), width: metal.width, height: metal.height,
                                       scale: Int(scale))
                }
                #expect(result.max <= (fits ? 40 : 96), "\(name): max channel difference \(result.max)")
                #expect(result.mean < 0.5, "\(name): mean channel difference \(result.mean)")
            }
        }
    }

    /// A rectangle's default curve is the circular one, drawn as before: no continuous bit in its quad, the same
    /// pixels as `.circular`, and Core Animation's circular corner.
    @MainActor @Test func circularCornersAreTheDefaultAndUnchanged() throws {
        let size = CGSize(width: 120, height: 40)
        for radius in [CGFloat(6), 12, 20] {
            let (implicit, surface) = try Self.metal(size, radius: radius, curve: nil, scale: 2)
            #expect(surface.renderer.quads.allSatisfy { $0.corners & ListQuad.continuousCorners == 0 })
            #expect(!surface.renderer.drawsContinuousCorners)
            let (explicit, _) = try Self.metal(size, radius: radius, curve: .circular, scale: 2)
            let same = diff(pixels(implicit), pixels(explicit))
            let reference = try #require(Self.coreAnimation(size, radius: radius, curve: .circular, scale: 2))
            let againstCA = diff(pixels(implicit), pixels(reference))
            print("METALCIRCULAR r\(Int(radius)) default-vs-circular max=\(same.max) against-ca max=\(againstCA.max) mean=\(againstCA.mean)")
            #expect(same.max == 0)
            #expect(againstCA.mean < 0.5)
        }
        let (_, continuous) = try Self.metal(size, radius: 12, curve: .continuous, scale: 2)
        #expect(continuous.renderer.quads.contains { $0.corners & ListQuad.continuousCorners != 0 })
        #expect(MemoryLayout<ListQuad>.stride == 128)
    }

    /// The field is negative inside the shape and positive outside, zero on the curve's ends on each edge.
    @Test func theContinuousFieldIsSignedAlongTheCurve() {
        let outline = ListContinuousCorner.outline()
        #expect(ListContinuousCorner.inside(SIMD2(1.5, 1.5), outline: outline))
        #expect(!ListContinuousCorner.inside(SIMD2(0.05, 0.05), outline: outline))
        #expect(ListContinuousCorner.inside(SIMD2(0.2, 1.6), outline: outline))
        let side = ListContinuousCorner.side
        let field = ListContinuousCorner.field
        let corner = Double(field[0]) / 65_535 * 2 * ListContinuousCorner.range - ListContinuousCorner.range
        let deep = Double(field[side * side - 1]) / 65_535 * 2 * ListContinuousCorner.range - ListContinuousCorner.range
        print("METALCORNER-FIELD corner=\(corner) deep=\(deep)")
        #expect(corner > 0.3 && deep < -1)
    }
}
