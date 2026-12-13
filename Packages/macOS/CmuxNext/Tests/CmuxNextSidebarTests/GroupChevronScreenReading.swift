import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import QuartzCore
import Testing

// How `GroupChevronDirectionTests` reads an arrow: where it points on screen, never the glyph's angle alone. The same
// angle draws up or down depending on the layers above the glyph, which is how an arrow came to point up.
extension GroupChevronDirectionTests {
    /// Where an arrow points on screen.
    enum Facing: String { case right, down, up, left }

    /// One inked pixel of a picture, counted from the picture's top left.
    struct Dot {
        var x: Double
        var y: Double
    }

    static func views<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        root.subviews.flatMap { sub in ((sub as? View).map { [$0] } ?? []) + views(type, in: sub) }
    }

    /// The header's chevron view and its glyph: the one layer the view adds to its own.
    static func chevron(_ header: GroupHeaderRowView) throws -> (view: DisclosureChevronView, glyph: CALayer) {
        let view = try #require(views(DisclosureChevronView.self, in: header).first, "the header has no chevron view")
        let glyph = try #require(view.layer?.sublayers?.first, "the chevron view has no glyph layer")
        return (view, glyph)
    }

    /// The layer's model turn, in radians.
    static func rotation(_ layer: CALayer) -> CGFloat {
        CGFloat((layer.value(forKeyPath: DisclosureChevronView.rotation) as? NSNumber)?.doubleValue ?? 0)
    }

    /// A turn's start or end as the animation holds it, in radians.
    static func radians(_ value: Any?) -> CGFloat? {
        (value as? NSNumber).map { CGFloat($0.doubleValue) }
    }

    /// `layer` and every layer above it, up to the root of the tree it is linked into now.
    static func chain(_ layer: CALayer) -> [CALayer] {
        var chain = [layer]
        while let up = chain[chain.count - 1].superlayer { chain.append(up) }
        return chain
    }

    /// The owner of each layer of `layers` and whether its geometry is flipped, innermost first.
    static func describe(_ layers: [CALayer]) -> String {
        layers.map { layer in
            let owner = layer.delegate.map { String(describing: type(of: $0)) } ?? "-"
            return owner + (layer.isGeometryFlipped ? "[flipped]" : "[]")
        }.joined(separator: " < ")
    }

    /// Where the glyph's nose heads on screen (x to the right, y down, unit length) when the glyph is turned `turn`
    /// radians (nil: as its model stands). The chevron image points along the glyph's +x axis, so the nose is the point
    /// one unit along the turned axis, carried through every layer from the glyph's host to the root of the window's
    /// tree as the tree is linked now. Throws when those layers do not reach the window: a glyph cut from it is not on
    /// screen, and the window's next frame links it.
    static func heading(_ glyph: CALayer, turn: CGFloat? = nil, in window: NSWindow) throws -> CGVector {
        let layers = chain(glyph)
        let content = try #require(window.contentView?.layer, "the window's content view has no layer")
        try #require(layers.contains(where: { $0 === content }), "the arrow's layers do not reach the window: \(describe(layers))")
        let host = try #require(glyph.superlayer, "the glyph is in no layer")
        let root = layers[layers.count - 1]
        let angle = turn ?? rotation(glyph)
        let center = glyph.position
        let nose = CGPoint(x: center.x + cos(angle), y: center.y + sin(angle))
        let from = host.convert(center, to: root), to = host.convert(nose, to: root)
        // The root of a window's tree counts y upward unless its own geometry is flipped; the screen is read downward.
        let down = root.isGeometryFlipped ? to.y - from.y : from.y - to.y
        let right = to.x - from.x
        let length = max((right * right + down * down).squareRoot(), CGFloat.leastNonzeroMagnitude)
        return CGVector(dx: right / length, dy: down / length)
    }

    /// The side `heading` points to, nil when it points to none of the four (within about 11 degrees: a lifted card may
    /// lean a little, an arrow a quarter turn off never passes).
    static func facing(_ heading: CGVector) -> Facing? {
        let slack: CGFloat = 0.2
        if abs(heading.dx - 1) < slack, abs(heading.dy) < slack { return .right }
        if abs(heading.dx) < slack, abs(heading.dy - 1) < slack { return .down }
        if abs(heading.dx) < slack, abs(heading.dy + 1) < slack { return .up }
        if abs(heading.dx + 1) < slack, abs(heading.dy) < slack { return .left }
        return nil
    }

    /// AppKit's own picture of the window's content, as it would draw it now.
    static func picture(of window: NSWindow) throws -> NSBitmapImageRep {
        let root = try #require(window.contentView, "the window has no content view")
        let picture = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds), "no bitmap for the window's content")
        root.cacheDisplay(in: root.bounds, to: picture)
        return picture
    }

    /// Where the chevron's ink points in `picture` (a picture of the window's whole content): read in the glyph's own
    /// square, a point wider on each side. Nil when the square holds no ink.
    static func inkFacing(_ picture: NSBitmapImageRep, of chevron: DisclosureChevronView, in window: NSWindow) throws -> Facing? {
        let root = try #require(window.contentView, "the window has no content view")
        let side = min(chevron.glyphSide, chevron.bounds.width, chevron.bounds.height) + 2
        let square = NSRect(x: chevron.bounds.midX - side / 2, y: chevron.bounds.midY - side / 2, width: side, height: side)
        let box = root.convert(square, from: chevron)
        let scale = CGFloat(picture.pixelsWide) / max(root.bounds.width, 1)
        // A picture's rows run from its top; a view's y does only when it is flipped.
        let top = root.isFlipped ? box.minY : root.bounds.height - box.maxY
        return inkFacing(picture, box: CGRect(x: box.minX * scale, y: top * scale, width: box.width * scale, height: box.height * scale))
    }

    /// Where the ink in `box` of `picture` (pixels, rows from the top) points. A chevron's nose is where its two arms
    /// meet, so of the two halves of the ink the one with the arms apart is the tail. Ink is what differs from the
    /// box's commonest shade (its median), so it reads dark on light and light on dark. Nil with no ink.
    static func inkFacing(_ picture: NSBitmapImageRep, box: CGRect) -> Facing? {
        let x0 = max(0, Int(box.minX.rounded(.down))), y0 = max(0, Int(box.minY.rounded(.down)))
        let x1 = min(picture.pixelsWide, Int(box.maxX.rounded(.up))), y1 = min(picture.pixelsHigh, Int(box.maxY.rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }
        let width = x1 - x0
        var shades: [Double] = []
        shades.reserveCapacity(width * (y1 - y0))
        for y in y0..<y1 {
            for x in x0..<x1 {
                guard let color = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                    shades.append(0.5)
                    continue
                }
                let alpha = Double(color.alphaComponent)
                let light = 0.299 * Double(color.redComponent) + 0.587 * Double(color.greenComponent) + 0.114 * Double(color.blueComponent)
                shades.append(light * alpha + 0.5 * (1 - alpha)) // a clear pixel reads as mid grey, apart from black and white ink
            }
        }
        let ground = shades.sorted()[shades.count / 2]
        let reach = shades.reduce(0) { max($0, abs($1 - ground)) }
        guard reach > 0.08 else { return nil }
        var ink: [Dot] = []
        for (index, shade) in shades.enumerated() where abs(shade - ground) > reach / 2 {
            ink.append(Dot(x: Double(index % width), y: Double(index / width)))
        }
        guard ink.count >= 6 else { return nil }
        let minX = ink.reduce(Double.infinity) { min($0, $1.x) }, maxX = ink.reduce(-Double.infinity) { max($0, $1.x) }
        let minY = ink.reduce(Double.infinity) { min($0, $1.y) }, maxY = ink.reduce(-Double.infinity) { max($0, $1.y) }
        let midX = (minX + maxX) / 2, midY = (minY + maxY) / 2
        if maxX - minX >= maxY - minY {
            // The arms spread sideways: the arrow points up or down, toward the half where they meet.
            let top = spread(ink.filter { $0.y < midY }.map { abs($0.x - midX) })
            let bottom = spread(ink.filter { $0.y > midY }.map { abs($0.x - midX) })
            return top > bottom ? .down : .up
        }
        let left = spread(ink.filter { $0.x < midX }.map { abs($0.y - midY) })
        let right = spread(ink.filter { $0.x > midX }.map { abs($0.y - midY) })
        return left > right ? .right : .left
    }

    /// The mean of `distances`, zero for none.
    static func spread(_ distances: [Double]) -> Double {
        distances.isEmpty ? 0 : distances.reduce(0, +) / Double(distances.count)
    }

    /// `image` drawn on white at four pixels a point, for reading its ink.
    static func picture(of image: NSImage) throws -> NSBitmapImageRep {
        let width = max(1, Int(image.size.width.rounded(.up))) * 4, height = max(1, Int(image.size.height.rounded(.up))) * 4
        let picture = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                                   "no bitmap for the image")
        let context = try #require(NSGraphicsContext(bitmapImageRep: picture), "no drawing context for the bitmap")
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let whole = NSRect(x: 0, y: 0, width: width, height: height)
        NSColor.white.setFill()
        whole.fill()
        image.draw(in: whole, from: .zero, operation: .sourceOver, fraction: 1)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return picture
    }
}
