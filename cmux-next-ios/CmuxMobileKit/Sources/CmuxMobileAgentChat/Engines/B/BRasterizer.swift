#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import Synchronization
import UIKit

/// A drawn row's pixels: the row cut into tiles at most `BRasterizer.tileHeight` tall, each one
/// bitmap, drawn off the main thread. The main thread only hands each tile to a layer
/// (`BDrawnNode.show`), so a row that scrolls in costs a `contents` assignment, never a text draw.
final class BRaster: @unchecked Sendable {
    struct Tile {
        let rect: CGRect
        let image: CGImage
    }

    let tiles: [Tile]
    let size: CGSize
    let scale: CGFloat
    let bytes: Int

    init(tiles: [Tile], size: CGSize, scale: CGFloat) {
        self.tiles = tiles
        self.size = size
        self.scale = scale
        bytes = tiles.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height }
    }
}

/// What a raster is drawn for, besides the layout itself: the light or dark style, the screen's
/// scale, the row's width with its margins, and the per-row state drawn into it (files viewed,
/// the copy button's checkmark).
struct BRasterRequest: Sendable, Hashable {
    var style: UIUserInterfaceStyle
    var category: UIContentSizeCategory
    var scale: CGFloat
    var width: CGFloat
    var margin: CGFloat
    var viewed: Set<Int> = []
    /// Symbols drawn as another symbol (by index): the copy button's checkmark after a copy.
    var symbolOverrides: [Int: String] = [:]

    var traits: UITraitCollection {
        let style = style, scale = scale, category = category
        return UITraitCollection { traits in
            traits.userInterfaceStyle = style
            traits.displayScale = scale
            traits.preferredContentSizeCategory = category
        }
    }
}

/// A job's "never mind": set on the main thread when the row it draws scrolled far away or
/// changed again, read by the worker before it starts.
final class BFlag: Sendable {
    private let value = Atomic<Bool>(false)
    func cancel() { value.store(true, ordering: .relaxed) }
    var isCancelled: Bool { value.load(ordering: .relaxed) }
}

/// Draws `ChatNativeLayout.Drawn` rows into bitmaps the way `ChatNativeRowCell` draws them with
/// views: boxes under everything, then the rule, separators, text runs (as a multi-line `UILabel`
/// draws them: no font leading, centred in their frame), SF Symbols centred in theirs, and quote
/// bars. Diff lines that scroll sideways stay live views over the bitmap (`BDrawnNode`).
///
/// Safe off the main thread: UIKit string, image and path drawing into an image renderer's context,
/// with the row's trait collection made current on the drawing thread for its dynamic colours.
enum BRasterizer {
    /// Tall rows (a pasted log, a long answer block) are cut into tiles this tall, so no one bitmap
    /// grows past the GPU's texture limit and a tile off screen can be dropped on its own.
    static let tileHeight: CGFloat = 512

    static func render(_ drawn: ChatNativeLayout.Drawn, height: CGFloat, request: BRasterRequest, flag: BFlag? = nil) -> BRaster? {
        let size = CGSize(width: max(request.width, 1), height: max(height, 1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = request.scale
        format.opaque = false
        // 4 bytes a pixel: the extended range doubles every tile for text that never needs it.
        format.preferredRange = .standard
        let traits = request.traits
        var tiles: [BRaster.Tile] = []
        var y: CGFloat = 0
        while y < size.height {
            if flag?.isCancelled == true { return nil }
            let rect = CGRect(x: 0, y: y, width: size.width, height: min(tileHeight, size.height - y))
            let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)
            let image = renderer.image { context in
                context.cgContext.translateBy(x: 0, y: -rect.minY)
                traits.performAsCurrent {
                    draw(drawn, clip: rect, request: request, traits: traits, in: context.cgContext)
                }
            }
            if let cgImage = image.cgImage { tiles.append(.init(rect: rect, image: cgImage)) }
            y += rect.height
        }
        return BRaster(tiles: tiles, size: size, scale: request.scale)
    }

    private static func draw(_ drawn: ChatNativeLayout.Drawn, clip: CGRect, request: BRasterRequest, traits: UITraitCollection,
                             in cg: CGContext) {
        let margin = request.margin
        func visible(_ frame: CGRect) -> Bool { frame.offsetBy(dx: margin, dy: 0).intersects(clip.insetBy(dx: 0, dy: -2)) }
        let separator = UIColor.separator.resolvedColor(with: traits)
        for box in drawn.boxes where visible(box.frame) {
            let frame = box.frame.offsetBy(dx: margin, dy: 0)
            cg.addPath(UIBezierPath(roundedRect: frame, cornerRadius: box.radius).cgPath)
            cg.setFillColor(box.fill.resolvedColor(with: traits).cgColor)
            cg.fillPath()
            if box.bordered {
                // As a layer's 0.5 pt border: drawn inside the frame.
                let inset = frame.insetBy(dx: 0.25, dy: 0.25)
                cg.addPath(UIBezierPath(roundedRect: inset, cornerRadius: max(0, box.radius - 0.25)).cgPath)
                cg.setStrokeColor(UIColor.separator.withAlphaComponent(0.5).resolvedColor(with: traits).cgColor)
                cg.setLineWidth(0.5)
                cg.strokePath()
            }
        }
        cg.setFillColor(separator.cgColor)
        if let rule = drawn.rule, visible(rule) { cg.fill(rule.offsetBy(dx: margin, dy: 0)) }
        for line in drawn.separators where visible(line) { cg.fill(line.offsetBy(dx: margin, dy: 0)) }
        for text in drawn.texts where visible(text.frame) {
            draw(text.text, in: text.frame.offsetBy(dx: margin, dy: 0))
        }
        var viewed = Set<Int>()
        for mark in drawn.viewedMarks where request.viewed.contains(mark.file) { viewed.insert(mark.symbol) }
        for (index, symbol) in drawn.symbols.enumerated() where visible(symbol.frame) {
            var image: UIImage?
            var color = symbol.color
            if viewed.contains(index) {
                image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
                color = .cmuxMobileSuccess
            } else if let other = request.symbolOverrides[index] {
                image = ChatSymbols.image(other, symbol.font)
            } else {
                image = ChatSymbols.image(symbol.name, symbol.font)
            }
            guard let image else { continue }
            // As a `.center` image view: the image at its own size in the middle of its frame.
            let frame = symbol.frame.offsetBy(dx: margin, dy: 0)
            let rect = CGRect(x: frame.midX - image.size.width / 2, y: frame.midY - image.size.height / 2,
                              width: image.size.width, height: image.size.height)
            image.withTintColor(color.resolvedColor(with: traits), renderingMode: .alwaysOriginal).draw(in: rect)
        }
        for bar in drawn.bars where visible(bar) {
            cg.addPath(UIBezierPath(roundedRect: bar.offsetBy(dx: margin, dy: 0), cornerRadius: 1.5).cgPath)
            cg.setFillColor(separator.cgColor)
            cg.fillPath()
        }
    }

    /// A text run as a multi-line `UILabel` draws it in `frame`: laid out with no font leading
    /// (`ChatNativeLayout.measureDrawn`), and centred vertically when the frame is taller.
    static func draw(_ text: NSAttributedString, in frame: CGRect) {
        guard text.length > 0 else { return }
        let drawn = drawnHeight(text, width: frame.width)
        let top = frame.minY + max(0, (frame.height - drawn) / 2)
        text.draw(with: CGRect(x: frame.minX, y: top, width: frame.width, height: max(frame.height, drawn) + 1),
                  options: [.usesLineFragmentOrigin], context: nil)
    }

    static func drawnHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let rect = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil)
        return (rect.height * 3).rounded(.up) / 3
    }

    /// The link under `point` (in the text's frame) of a text run drawn by `draw(_:in:)`: TextKit laid
    /// out as drawn, with the same vertical centring (`NativeMarkdownView.link(in:at:asDrawn:)`).
    static func link(in text: NSAttributedString, frame: CGRect, at point: CGPoint) -> URL? {
        guard text.length > 0 else { return nil }
        var point = point
        point.y -= max(0, (frame.height - drawnHeight(text, width: frame.width)) / 2)
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        manager.usesFontLeading = false
        let container = NSTextContainer(size: CGSize(width: frame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        var fraction: CGFloat = 0
        let glyph = manager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: &fraction)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).insetBy(dx: -4, dy: -4)
        guard rect.contains(point) else { return nil }
        let index = manager.characterIndexForGlyph(at: glyph)
        guard index < text.length else { return nil }
        return text.attribute(NativeMarkdownLayout.linkKey, at: index, effectiveRange: nil) as? URL
    }
}
#endif
