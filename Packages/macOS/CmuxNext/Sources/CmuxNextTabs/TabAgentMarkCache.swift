import AppKit
import CmuxAgentBrands

/// Agent brand marks drawn in the tab's tint (the mono style), cached per brand, tint, and scale.
final class TabAgentMarkCache {
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private struct Key: Hashable {
        let brand: String
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
        let size: CGFloat
        let scale: CGFloat
        let terminal: Bool
    }

    static let shared = TabAgentMarkCache()
    private let maxEntries: Int
    private var cache: [Key: CGImage] = [:]
    private var order: [Key] = []
    private(set) var renderCount = 0
    var count: Int { cache.count }

    init(maxEntries: Int = 256) {
        self.maxEntries = max(1, maxEntries)
    }

    /// The mark fills about the symbol's optical size inside the icon square.
    private static let fill: CGFloat = 0.82

    /// `terminal` draws the mark smaller on a soft rounded square of `tint` (a terminal agent's tab).
    func image(brand: String, tint: NSColor, size: CGFloat, scale: CGFloat, terminal: Bool = false) -> CGImage? {
        guard let spec = AgentBrandCatalog.spec(for: AgentBrandID(rawValue: brand))?.variant(forPointSize: Double(size)) else { return nil }
        let resolvedSRGB = tint.usingColorSpace(.sRGB)
        let key = resolvedSRGB.map {
            Key(
                brand: brand,
                red: $0.redComponent,
                green: $0.greenComponent,
                blue: $0.blueComponent,
                alpha: $0.alphaComponent,
                size: size,
                scale: scale,
                terminal: terminal
            )
        }
        if let key, let cached = cache[key] { return cached }
        renderCount += 1
        let resolved = resolvedSRGB ?? tint
        let pixels = Int((size * scale).rounded())
        guard pixels > 0, let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: Self.srgbSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        if terminal {
            let box = CGRect(x: 0, y: 0, width: pixels, height: pixels)
            context.addPath(CGPath(roundedRect: box, cornerWidth: box.width * AgentBrandCatalog.terminalTileCornerShare,
                                   cornerHeight: box.height * AgentBrandCatalog.terminalTileCornerShare, transform: nil))
            context.setFillColor(resolved.withAlphaComponent(resolved.alphaComponent * AgentBrandCatalog.terminalTileAlpha).cgColor)
            context.fillPath()
        }
        let side = CGFloat(pixels) * (terminal ? AgentBrandCatalog.terminalTileMarkShare : Self.fill)
        let inset = (CGFloat(pixels) - side) / 2
        AgentBrandRenderer.draw(
            spec, in: context, rect: CGRect(x: inset, y: inset, width: side, height: side),
            style: .mono, dark: false, monoColor: resolved.cgColor, flipped: false
        )
        guard let image = context.makeImage() else { return nil }
        if let key {
            if cache[key] == nil {
                if order.count >= maxEntries {
                    let evicted = order.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                order.append(key)
            }
            cache[key] = image
        }
        return image
    }
}
