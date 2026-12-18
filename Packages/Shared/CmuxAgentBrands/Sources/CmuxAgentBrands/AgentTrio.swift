import CoreGraphics
import CoreText
import Foundation

/// The New Agent Chat buttons' mark: the person's up to three most used agents' logos, each on a
/// round coin, fanned on a very slightly curved arc (a rainbow): the most used in the middle, on
/// top; the next to its left, the third to its right, each a little lower, smaller and tilted
/// outward, overlapping the middle by ``overlap``. Two agents fan to the right of the first; one
/// is a single coin. Every surface (macOS SwiftUI and AppKit menus, iOS views and system menus)
/// draws it through ``draw(in:size:dark:flipped:)``, so they all match.
///
/// ```swift
/// AgentTrio(catalog.newChatTrio ?? AgentTrio.placeholder).nsImage(size: 16)
/// ```
///
/// Which agents: acpmux's `newChatTrio` (`_acpmux/harnesses`), the person's most used, filled from
/// their last pick, their default and the agents installed, one per logo. ``placeholder`` before
/// the daemon answers.
public struct AgentTrio: Equatable, Sendable {
    /// Shown before the daemon's `newChatTrio` arrives.
    public static let placeholder = ["claude", "codex", "gemini"]
    /// A side coin's diameter, as a share of the middle one's.
    public static let sideScale: CGFloat = 0.94
    /// How much of a side coin the middle one covers, along the row.
    public static let overlap: CGFloat = 0.40
    /// How far a side coin sits below the middle one, as a share of the middle's diameter.
    public static let drop: CGFloat = 0.10
    /// A side coin's tilt outward, in degrees.
    public static let tilt: CGFloat = 10
    /// The gap cut around each coin over the one below it, as a share of the middle's diameter.
    public static let ring: CGFloat = 0.06
    /// A logo's side inside its coin, as a share of the coin.
    public static let markShare: CGFloat = 0.70

    /// The agents drawn, most used first: at most three.
    public let agents: [String]

    /// - Parameter agents: Harness ids, most used first; past the third are left out.
    public init(_ agents: [String]) {
        self.agents = Array(agents.prefix(3))
    }

    /// One coin: its center and diameter in the trio's box (top-left origin), its tilt in radians.
    public struct Coin: Equatable, Sendable {
        public let agent: String
        public let center: CGPoint
        public let diameter: CGFloat
        public let tilt: CGFloat
    }

    /// The trio's box when its middle coin is `size` across; zero for no agents.
    public func boxSize(size: CGFloat) -> CGSize {
        let (sideScale, overlap, drop) = (Self.sideScale, Self.overlap, Self.drop)
        let step = size * sideScale * (1 - overlap)
        switch agents.count {
        case ..<1: return .zero
        case 1: return CGSize(width: size, height: size)
        case 2: return CGSize(width: size + step, height: size + size * drop / 2)
        default: return CGSize(width: size + 2 * step, height: size + size * drop)
        }
    }

    /// The coins, bottom first: draw in this order.
    public func coins(size: CGFloat) -> [Coin] {
        let box = boxSize(size: size)
        let drop = Self.drop
        let side = size * Self.sideScale
        let step = side * (1 - Self.overlap)
        let radians = Self.tilt * .pi / 180
        let top = size / 2
        switch agents.count {
        case 0: return []
        case 1: return [Coin(agent: agents[0], center: CGPoint(x: size / 2, y: top), diameter: size, tilt: 0)]
        case 2:
            let lower = top + size * drop / 2 + (size - side) / 2
            return [
                Coin(agent: agents[1], center: CGPoint(x: size / 2 + step, y: lower), diameter: side, tilt: radians / 2),
                Coin(agent: agents[0], center: CGPoint(x: size / 2, y: top), diameter: size, tilt: 0),
            ]
        default:
            let lower = top + size * drop + (size - side) / 2
            let mid = box.width / 2
            return [
                Coin(agent: agents[1], center: CGPoint(x: mid - step, y: lower), diameter: side, tilt: -radians),
                Coin(agent: agents[2], center: CGPoint(x: mid + step, y: lower), diameter: side, tilt: radians),
                Coin(agent: agents[0], center: CGPoint(x: mid, y: top), diameter: size, tilt: 0),
            ]
        }
    }

    /// The spoken name of the trio: its agents' names, most used first.
    public var accessibilityName: String {
        agents.map { AgentBrandCatalog.spec(forAgent: $0)?.name ?? $0 }.joined(separator: ", ")
    }

    /// Draws the trio into `context`, its box at the origin, the middle coin `size`
    /// across. Each coin first clears a ring around itself, so the coins below show a clean gap
    /// on any surface.
    /// - Parameters:
    ///   - dark: whether the surface is dark: picks the coins' fill and the logos' tones.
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
        let gap = max(1, size * Self.ring)
        for coin in coins(size: size) {
            let r = coin.diameter / 2
            let disc = CGRect(x: coin.center.x - r, y: coin.center.y - r, width: coin.diameter, height: coin.diameter)
            context.saveGState()
            context.setBlendMode(.clear)
            context.fillEllipse(in: disc.insetBy(dx: -gap, dy: -gap))
            context.restoreGState()
            context.setFillColor(dark ? CGColor(red: 0.227, green: 0.227, blue: 0.235, alpha: 1) : CGColor(gray: 1, alpha: 1))
            context.fillEllipse(in: disc)
            if !dark {
                // A hairline so a white coin reads on a white surface.
                let line = max(0.5, size / 32)
                context.setStrokeColor(CGColor(gray: 0, alpha: 0.14))
                context.setLineWidth(line)
                context.strokeEllipse(in: disc.insetBy(dx: line / 2, dy: line / 2))
            }
            context.saveGState()
            context.translateBy(x: coin.center.x, y: coin.center.y)
            context.rotate(by: coin.tilt)
            let side = coin.diameter * Self.markShare
            let mark = CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
            if let spec = AgentBrandCatalog.spec(forAgent: coin.agent, pointSize: Double(side)) {
                AgentBrandRenderer.draw(spec, in: context, rect: mark, style: .brand, dark: dark,
                                        monoColor: CGColor(gray: dark ? 1 : 0, alpha: 1), flipped: true)
            } else {
                Self.monogram(coin.agent, in: context, rect: mark, dark: dark)
            }
            context.restoreGState()
        }
    }

    /// An agent with no logo: its first letter, in the system font, centered in `rect`.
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

    /// The trio as an image `scale` times its point box, for menus (an NSMenu item, an iOS system
    /// `Menu` label), which flatten views. Nil for no agents.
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
import SwiftUI

/// The New Agent Chat mark (``AgentTrio``) as a view: `agents` most used first, the middle coin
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

#if canImport(AppKit)
import AppKit

public extension AgentTrio {
    /// The trio for an AppKit menu item or button: drawn at the screen's scale, in the appearance
    /// it draws in, whenever AppKit renders it.
    func nsImage(size: CGFloat) -> NSImage? {
        let box = boxSize(size: size)
        guard box.width > 0 else { return nil }
        let image = NSImage(size: box, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            draw(in: context, size: size, dark: dark, flipped: true)
            return true
        }
        image.accessibilityDescription = accessibilityName
        return image
    }
}
#endif

#if canImport(UIKit)
import UIKit

public extension AgentTrio {
    /// The trio for a system `Menu` label or a UIKit view, with light and dark variants, so it
    /// follows the menu's appearance.
    func uiImage(size: CGFloat) -> UIImage? {
        let scale = UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 3
        guard let light = image(size: size, scale: scale, dark: false),
              let dark = image(size: size, scale: scale, dark: true) else { return nil }
        let image = UIImage(cgImage: light, scale: scale, orientation: .up)
        image.imageAsset?.register(UIImage(cgImage: dark, scale: scale, orientation: .up),
                                   with: UITraitCollection(userInterfaceStyle: .dark))
        image.accessibilityLabel = accessibilityName
        return image.withRenderingMode(.alwaysOriginal)
    }
}
#endif
