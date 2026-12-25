#if canImport(CoreGraphics)
public import CoreGraphics
import CoreText
import Foundation

/// The New Agent Chat buttons' mark: the person's up to three most used agents as app-icon tiles on a
/// very slightly curved arc, overlapping like a fan (Aziz 2026-12-18 picked this, look R, after the
/// bare logos felt off: a fan of identical shapes reads as deliberate, one of mismatched logos does
/// not). The most used is in front, in the middle; the next behind it on the left, the third on the
/// right, each a touch lower and turned outward. A thin ring is cut out of the side tiles around the
/// middle one, so it reads on any surface. Two agents: the second behind, to the right; one is a
/// single tile. Each tile is the agent's own colour (``Tile``), its logo drawn as vectors at the
/// context's resolution. Every tile is the same rounded square (``tilePath(half:)``) with the same
/// hairline border (``border(fill:dark:)``), whatever the brand: a brand's own tile is clipped to it, so
/// no agent's tile reads bigger, smaller or squarer than another's (Aziz 2026-12-21: "all the squares
/// should be equal dims but codex's is clearly smaller making it look so tight"). The iPhone app only (Aziz 2026-12-18: "its only for the ios app"; the Mac
/// keeps its single icon): its views, system menus and SwiftUI all draw it through
/// ``draw(in:size:dark:flipped:)``, so they all match.
///
/// ```swift
/// AgentTrio(catalog.newChatTrio ?? AgentTrio.placeholder).uiImage(size: 15)
/// ```
///
/// Which agents: acpmux's `newChatTrio` (`_acpmux/harnesses`), the person's most used, filled from
/// their last pick, their default and the agents installed, one per logo. ``placeholder`` before
/// the daemon answers.
public struct AgentTrio: Equatable, Sendable {
    /// Shown before the daemon's `newChatTrio` arrives.
    public static let placeholder = ["claude", "codex", "gemini"]
    /// The center-to-center distance between two tiles, as a share of a tile's side. 0.86: a tile
    /// behind shows 80% of its width past the front tile and its ring, so it reads as the same
    /// square as the front one, not a sliver (at 0.78 it showed 72%, and Codex's knot touched both
    /// of its edges). Aziz 2026-12-21 picked this over 0.92, with every logo centered in its whole
    /// tile (``markRect(agent:size:)``).
    public static let step: CGFloat = 0.86
    /// How far a side tile sits below the middle one, as a share of a tile's side.
    public static let drop: CGFloat = 0.13
    /// A side tile's turn outward, in degrees.
    public static let tilt: CGFloat = 7
    /// A tile's corner radius, as a share of its side (an app icon's).
    public static let corner: CGFloat = 0.24
    /// The logo's side inside its tile, as a share of the tile's.
    public static let markShare: CGFloat = 0.6
    /// How far every tile's hairline is from its own fill, in CIE lightness (L*, 0 to 100):
    /// lighter on a dark surface, darker on a light one. A fixed white line read as a thick grey
    /// outline on Codex's black tile and vanished on Claude's orange one (Aziz 2026-12-21: "i feel
    /// like the openai border is thicker than other borders"); the same step in L* reads the same
    /// on every colour.
    public static let borderContrast: CGFloat = 8
    /// The ring cut out of the tiles behind the middle one, as a share of a tile's side (at least 0.75 pt).
    public static let ring: CGFloat = 0.055
    /// A mark whose ink reads smaller than its box (Gemini's thin four-point star) is drawn this much
    /// larger in its tile, so it looks as big as the others (Aziz 2026-12-18).
    public static let opticalScale: [AgentBrandID: CGFloat] = [.gemini: 1.2]

    /// The agents drawn, most used first: at most three.
    public let agents: [String]

    /// - Parameter agents: Harness ids, most used first; past the third are left out.
    public init(_ agents: [String]) {
        self.agents = Array(agents.prefix(3))
    }

    /// One tile: its center and side in the trio's box (top-left origin), its turn in radians.
    public struct Logo: Equatable, Sendable {
        public let agent: String
        public let center: CGPoint
        public let side: CGFloat
        public let tilt: CGFloat
    }

    /// How a tile is painted: its fill, and its logo in the brand's own colours or in one colour.
    /// The border is not the brand's: every tile's is the same step from its fill (``border(fill:dark:)``).
    struct Tile {
        let fill: CGColor
        /// nil: the logo in its brand colours (a multicolour mark on a white tile); else this colour.
        let mark: CGColor?

        /// The rule: a brand with its own tile keeps it; a multicolour mark (per-path tones or
        /// gradients) sits on white; a one-colour brand fills the tile with its colour under a white
        /// logo; a black-and-white brand is a black tile with a white logo.
        init(agent: String, dark: Bool) {
            let white = CGColor(gray: 1, alpha: 1), black = CGColor(gray: 0, alpha: 1)
            guard let spec = AgentBrandCatalog.spec(forAgent: agent) else {
                (fill, mark) = (CGColor(gray: 0.56, alpha: 1), white)
                return
            }
            if let tile = spec.tile {
                (fill, mark) = (Self.color(tile.tone.rgb(dark: dark)), nil)
            } else if !spec.overlays.isEmpty || spec.paths.contains(where: { $0.tone != nil }) {
                (fill, mark) = (white, nil)
            } else if spec.tone.light == spec.tone.dark, (0.08...0.92).contains(Self.luminance(spec.tone.light)) {
                (fill, mark) = (Self.color(spec.tone.light), white)
            } else {
                (fill, mark) = (black, white)
            }
        }

        static func color(_ rgb: UInt32) -> CGColor {
            CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                    blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }

        static func luminance(_ rgb: UInt32) -> CGFloat {
            (0.2126 * CGFloat((rgb >> 16) & 0xFF) + 0.7152 * CGFloat((rgb >> 8) & 0xFF) + 0.0722 * CGFloat(rgb & 0xFF)) / 255
        }
    }

    /// The room a turned tile's corners need past its upright box, on every side.
    static func margin(size: CGFloat) -> CGFloat {
        let radians = tilt * .pi / 180
        return size * (cos(radians) + sin(radians) - 1) / 2
    }

    /// The trio's box when each tile is `size` across; zero for no agents.
    public func boxSize(size: CGFloat) -> CGSize {
        let step = size * Self.step, drop = size * Self.drop, pad = 2 * Self.margin(size: size)
        switch agents.count {
        case ..<1: return .zero
        case 1: return CGSize(width: size, height: size)
        case 2: return CGSize(width: size + step + pad, height: size + drop / 2 + pad)
        default: return CGSize(width: size + 2 * step + pad, height: size + drop + pad)
        }
    }

    /// The tiles, back to front: draw in this order.
    public func logos(size: CGFloat) -> [Logo] {
        let step = size * Self.step, drop = size * Self.drop, pad = Self.margin(size: size)
        let radians = Self.tilt * .pi / 180
        let top = pad + size / 2
        switch agents.count {
        case 0: return []
        case 1: return [Logo(agent: agents[0], center: CGPoint(x: size / 2, y: size / 2), side: size, tilt: 0)]
        case 2:
            let first = pad + size / 2
            return [
                Logo(agent: agents[1], center: CGPoint(x: first + step, y: top + drop / 2), side: size, tilt: radians / 2),
                Logo(agent: agents[0], center: CGPoint(x: first, y: top), side: size, tilt: 0),
            ]
        default:
            let mid = boxSize(size: size).width / 2
            return [
                Logo(agent: agents[1], center: CGPoint(x: mid - step, y: top + drop), side: size, tilt: -radians),
                Logo(agent: agents[2], center: CGPoint(x: mid + step, y: top + drop), side: size, tilt: radians),
                Logo(agent: agents[0], center: CGPoint(x: mid, y: top), side: size, tilt: 0),
            ]
        }
    }

    /// The spoken name of the trio: its agents' names, most used first.
    public var accessibilityName: String {
        agents.map { AgentBrandCatalog.spec(forAgent: $0)?.name ?? $0 }.joined(separator: ", ")
    }

    /// Draws the trio into `context`, its box at the origin, each tile `size` across, as vectors at
    /// the context's own resolution.
    /// - Parameters:
    ///   - dark: whether the surface is dark: picks the tiles' tones and hairlines.
    ///   - flipped: true when the context's origin is top-left (SwiftUI, UIKit, a flipped NSView).
    public func draw(in context: CGContext, size: CGFloat, dark: Bool, flipped: Bool = true) {
        let box = boxSize(size: size)
        guard box.width > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if !flipped {
            context.translateBy(x: 0, y: box.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        // One layer, so the ring clears only the tiles behind, never the surface under the trio.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }
        let ring = Self.ringWidth(size: size)
        let tiles = logos(size: size)
        let line = Self.borderWidth(size: size)
        for (index, logo) in tiles.enumerated() {
            context.saveGState()
            context.translateBy(x: logo.center.x, y: logo.center.y)
            context.rotate(by: logo.tilt)
            let half = logo.side / 2
            let isFront = index == tiles.count - 1
            if isFront, tiles.count > 1 {
                context.saveGState()
                context.setBlendMode(.clear)
                context.addPath(Self.tilePath(half: half + ring))
                context.fillPath()
                context.restoreGState()
            }
            let tile = Tile(agent: logo.agent, dark: dark)
            let square = Self.tilePath(half: half)
            context.addPath(square)
            context.setFillColor(tile.fill)
            context.fillPath()
            let mark = Self.markRect(agent: logo.agent, size: size)
            context.saveGState()
            // Whatever a brand draws stays inside the one square every tile shares.
            context.addPath(square)
            context.clip()
            if let spec = AgentBrandCatalog.spec(forAgent: logo.agent, pointSize: Double(mark.width)) {
                if spec.tile != nil {
                    // A brand with its own tile: its art placed as its tile fills ours, on our square
                    // in the tile's colour (``Tile``). Its own tile is left out: Kiro's and Groq's
                    // corners are squarer than ours, and a second edge over ours grew every tile.
                    AgentBrandRenderer.draw(spec, in: context, rect: CGRect(x: -half, y: -half, width: logo.side, height: logo.side),
                                            style: .brand, dark: dark, monoColor: CGColor(gray: 1, alpha: 1), flipped: true,
                                            paintsTile: false)
                } else {
                    AgentBrandRenderer.draw(spec, in: context, rect: mark, style: tile.mark == nil ? .brand : .mono, dark: dark,
                                            monoColor: tile.mark ?? CGColor(gray: 1, alpha: 1), flipped: true)
                }
            } else {
                Self.monogram(logo.agent, in: context, rect: mark, dark: true)
            }
            context.restoreGState()
            // The same hairline on every tile, inside its edge, so each square's outline reads the
            // same on any surface: before, only a black or white tile had one, and a black tile on
            // a dark menu read smaller than the coloured tile beside it.
            context.addPath(Self.tilePath(half: half - line / 2))
            context.setStrokeColor(Self.border(fill: tile.fill, dark: dark))
            context.setLineWidth(line)
            context.strokePath()
            context.restoreGState()
        }
    }

    /// The ring cut out of the tiles behind around the front one, in points.
    static func ringWidth(size: CGFloat) -> CGFloat {
        max(0.75, size * ring)
    }

    /// The share of a tile behind that shows past the front tile and its ring.
    static func shown(size: CGFloat) -> CGFloat {
        guard size > 0 else { return 1 }
        return min(1, step - ringWidth(size: size) / size)
    }

    /// A tile's border colour: its fill mixed toward white (dark surface) or black (light) until it
    /// is ``borderContrast`` lighter or darker in L*, or as far as it can go (a white tile on a
    /// dark surface, a black one on a light surface, which stand out on their own).
    static func border(fill: CGColor, dark: Bool) -> CGColor {
        let rgb = components(fill), toward: CGFloat = dark ? 1 : 0
        let want = lightness(rgb) + (dark ? borderContrast : -borderContrast)
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<24 {
            let mid = (low + high) / 2, l = lightness(mix(rgb, toward, mid))
            if dark ? l < want : l > want { low = mid } else { high = mid }
        }
        let out = mix(rgb, toward, high)
        return CGColor(srgbRed: out.r, green: out.g, blue: out.b, alpha: 1)
    }

    typealias RGB = (r: CGFloat, g: CGFloat, b: CGFloat)

    /// A colour's sRGB components.
    static func components(_ color: CGColor) -> RGB {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let c = color.converted(to: srgb, intent: .defaultIntent, options: nil)?.components, c.count >= 3
        else {
            let gray = color.components?.first ?? 0
            return (gray, gray, gray)
        }
        return (c[0], c[1], c[2])
    }

    static func mix(_ rgb: RGB, _ toward: CGFloat, _ amount: CGFloat) -> RGB {
        (rgb.r + (toward - rgb.r) * amount, rgb.g + (toward - rgb.g) * amount, rgb.b + (toward - rgb.b) * amount)
    }

    /// CIE L* of an sRGB colour: 0 black, 100 white, even steps read as even.
    static func lightness(_ rgb: RGB) -> CGFloat {
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let y = 0.2126 * linear(rgb.r) + 0.7152 * linear(rgb.g) + 0.0722 * linear(rgb.b)
        return y > 216.0 / 24389 ? 116 * cbrt(y) - 16 : y * 24389 / 27
    }

    /// Every tile's border width: half a point, growing with large tiles.
    static func borderWidth(size: CGFloat) -> CGFloat {
        max(0.5, size / 30)
    }

    /// A tile's logo, in the tile's own upright frame (its center at the origin): centered and the
    /// same size in every tile, in front or behind, left or right, so its margins are even (Aziz
    /// 2026-12-21: "i dislike how the margins around the icon in the square differ based on
    /// whether it's placed in the left or right"; centering it in the part that showed did that).
    static func markRect(agent: String, size: CGFloat) -> CGRect {
        let side = size * markShare * optical(agent)
        return CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
    }

    /// A tile's rounded square, centered on the origin, `half` its half side.
    static func tilePath(half: CGFloat) -> CGPath {
        let radius = (half * 2) * corner
        return CGPath(roundedRect: CGRect(x: -half, y: -half, width: half * 2, height: half * 2),
                      cornerWidth: min(radius, half), cornerHeight: min(radius, half), transform: nil)
    }

    /// A logo's drawn side over its share of the tile: above 1 for a mark that reads small.
    static func optical(_ agent: String) -> CGFloat {
        AgentBrandCatalog.brand(for: agent).flatMap { opticalScale[$0] } ?? 1
    }

    /// An agent with no logo: its first letter, in the system font, centered in `rect` (white on its grey tile).
    static func monogram(_ agent: String, in context: CGContext, rect: CGRect, dark: Bool) {
        guard let letter = agent.trimmingCharacters(in: .whitespaces).first.map({ String($0).uppercased() }) else { return }
        let font = CTFontCreateUIFontForLanguage(.system, rect.height * 0.8, nil)
            ?? CTFontCreateWithName("Helvetica Neue" as CFString, rect.height * 0.8, nil)
        let bold = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitBold, .traitBold) ?? font
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: bold,
            kCTForegroundColorAttributeName: CGColor(gray: dark ? 0.92 : 0.15, alpha: 1),
        ]
        guard let text = CFAttributedStringCreate(nil, letter as CFString, attributes as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.saveGState()
        // The context is top-left; Core Text draws bottom-up.
        context.textMatrix = .identity
        context.translateBy(x: rect.midX - bounds.midX, y: rect.midY + bounds.midY)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// The trio as an image `scale` times its point box, for menus (an iOS system `Menu` label),
    /// which flatten views. Nil for no agents.
    public func image(size: CGFloat, scale: CGFloat, dark: Bool) -> CGImage? {
        let box = boxSize(size: size)
        let width = Int((box.width * scale).rounded(.up)), height = Int((box.height * scale).rounded(.up))
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        draw(in: context, size: size, dark: dark, flipped: false)
        return context.makeImage()
    }
}

#if canImport(SwiftUI)
public import SwiftUI

/// The New Agent Chat mark (``AgentTrio``) as a view: `agents` most used first, each tile
/// `size` across. Its frame is ``AgentTrio/boxSize(size:)``.
public struct AgentTrioMark: View {
    private let trio: AgentTrio
    private let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    public init(agents: [String], size: CGFloat = 16) {
        trio = AgentTrio(agents)
        self.size = size
    }

    public var body: some View {
        let box = trio.boxSize(size: size)
        Canvas { context, _ in
            context.withCGContext { cg in
                trio.draw(in: cg, size: size, dark: colorScheme == .dark)
            }
        }
        .frame(width: box.width, height: box.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(trio.accessibilityName))
        .accessibilityAddTraits(.isImage)
    }
}
#endif

#if canImport(UIKit)
public import UIKit

public extension AgentTrio {
    /// The trio for a UIKit view, with light and dark variants in one image asset, so it follows
    /// the view's appearance. (A `UIImage(cgImage:)` has no asset of its own to register a dark
    /// variant on, so the asset is made here.)
    func uiImage(size: CGFloat) -> UIImage? {
        guard let light = uiImage(size: size, dark: false),
              let dark = uiImage(size: size, dark: true) else { return nil }
        let asset = UIImageAsset()
        asset.register(light, with: UITraitCollection(userInterfaceStyle: .light))
        asset.register(dark, with: UITraitCollection(userInterfaceStyle: .dark))
        let image = asset.image(with: UITraitCollection.current)
        image.accessibilityLabel = accessibilityName
        return image.withRenderingMode(.alwaysOriginal)
    }

    /// The trio for one appearance: a system menu or toolbar flattens its label to an image drawn
    /// once, so it takes the scheme the bar shows in.
    func uiImage(size: CGFloat, dark: Bool) -> UIImage? {
        // At least 3x, so a menu's flattened image stays sharp on every screen and when the system scales it.
        let scale = max(UITraitCollection.current.displayScale, 3)
        guard let image = image(size: size, scale: scale, dark: dark) else { return nil }
        let out = UIImage(cgImage: image, scale: scale, orientation: .up).withRenderingMode(.alwaysOriginal)
        out.accessibilityLabel = accessibilityName
        return out
    }
}
#endif
#endif
