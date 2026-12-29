public import AppKit

/// The cmux menu bar icon, the same one cmux-classic shows (user 2026-10-28: "cmux-next menubar logo
/// needs to be same icon as cmux-classic"): the cmux center-mark chevron from
/// `Icon Center Image Artwork.svg`, drawn in an 18 by 18 pt template image at classic's glyph rect,
/// so it has classic's shape and size and follows the menu bar's light, dark and tinted looks.
///
/// Classic draws it in `MenuBarIconRenderer` (`Sources/App/MenuBarExtraController.swift` on `main`);
/// this draws the same path without classic's unread badge. The image draws on demand at each
/// backing scale, so it stays sharp on Retina and non-Retina displays.
///
/// ```swift
/// let extra = MenuBarExtra(registry: registry, icon: MenuBarIcon().image(), host: services)
/// ```
nonisolated public struct MenuBarIcon: Sendable {
    /// The image's size in points: classic's status item bitmap.
    public static let size = NSSize(width: 18, height: 18)
    /// Where the chevron sits in the image (points, origin bottom left): classic's glyph rect.
    static let glyphRect = NSRect(x: 1.2, y: 1.5, width: 11.6, height: 15.0)
    /// The Computer Use dot: a filled circle at the image's top right, in the space the chevron's
    /// right half leaves (classic drew its unread badge in the same corner).
    static let dotRect = NSRect(x: 12.2, y: 11.2, width: 5.6, height: 5.6)
    /// The clear ring cut around the dot, so it reads apart from the chevron on any menu bar.
    static let dotGap: CGFloat = 1.2

    private struct KiteArc: Sendable {
        let corner: CGPoint
        let next: CGPoint
        let radius: CGFloat
    }

    private struct KiteGeometry: Sendable {
        let start: CGPoint
        let arcs: [KiteArc]
    }

    private static let chevronPoints: [CGPoint] = makeChevronPoints(in: glyphRect)
    private static let kiteGeometry: KiteGeometry = makeComputerUseKiteGeometry(in: NSRect(x: 2.0, y: 1.5, width: 14.0, height: 15.0))

    /// Makes the icon value; it holds no state.
    public init() {}

    /// A new template image of the icon (each caller may set its own accessibility label).
    /// `badged` adds the Computer Use dot (an agent acts through Computer Use now).
    public func image(badged: Bool = false) -> NSImage {
        let image = NSImage(size: Self.size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(CGColor.black)
            ctx.addLines(between: Self.chevronPoints)
            ctx.closePath()
            ctx.fillPath()
            if badged {
                // A template image is one ink: the gap is cleared out of the chevron, then the dot drawn.
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: Self.dotRect.insetBy(dx: -Self.dotGap, dy: -Self.dotGap))
                ctx.setBlendMode(.normal)
                ctx.fillEllipse(in: Self.dotRect)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The dedicated Computer Use menu bar icon: the cmux NEXT Computer Use logo kite
    /// (`computerUseTile.png`) drawn as an 18 by 18 pt template image.
    public func computerUseImage() -> NSImage {
        let image = NSImage(size: Self.size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(CGColor.black)
            ctx.move(to: Self.kiteGeometry.start)
            for arc in Self.kiteGeometry.arcs {
                ctx.addArc(tangent1End: arc.corner, tangent2End: arc.next, radius: arc.radius)
            }
            ctx.closePath()
            ctx.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The cmux NEXT Computer Use logo kite (`computerUseTile.png`, 192 px grid, y down) mapped into `rect` (y up).
    private static func makeComputerUseKiteGeometry(in rect: NSRect) -> KiteGeometry {
        let minX: CGFloat = 21.0, minY: CGFloat = 28.0, spanX: CGFloat = 147.0, spanY: CGFloat = 162.0
        let scale = min(rect.width / spanX, rect.height / spanY)
        let ox = rect.minX + (rect.width - spanX * scale) / 2
        let oy = rect.minY + (rect.height - spanY * scale) / 2
        let corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = [
            (21.0, 28.0, 16.0), (168.0, 91.0, 8.0), (112.0, 124.0, 6.0), (84.5, 190.0, 15.0),
        ]
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + (x - minX) * scale, y: oy + (spanY - (y - minY)) * scale)
        }
        let first = corners[0], last = corners[corners.count - 1]
        let start = pt((last.x + first.x) / 2, (last.y + first.y) / 2)
        let arcs = corners.indices.map { i -> KiteArc in
            let c = corners[i], n = corners[(i + 1) % corners.count]
            return KiteArc(corner: pt(c.x, c.y), next: pt(n.x, n.y), radius: c.radius * scale)
        }
        return KiteGeometry(start: start, arcs: arcs)
    }

    /// The cmux center-mark path from `Icon Center Image Artwork.svg` (its bounds x 384...753,
    /// y 255...768, y down), mapped into `rect` (y up).
    private static func makeChevronPoints(in rect: NSRect) -> [CGPoint] {
        let minX: CGFloat = 384, minY: CGFloat = 255, width: CGFloat = 369, height: CGFloat = 513
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + (x - minX) / width * rect.width,
                    y: rect.minY + (1 - (y - minY) / height) * rect.height)
        }
        return [
            point(384, 255), point(753, 511.5), point(384, 768),
            point(384, 654), point(582.692, 511.5), point(384, 369),
        ]
    }
}

/// The menu bar item's own strings.
nonisolated enum MenuBarExtraStrings {
    /// The icon's accessibility label while an agent acts through Computer Use.
    static func computerUseActive(_ app: String) -> String {
        String(localized: "menuBar.computerUseActive", defaultValue: "\(app), an agent is using Computer Use", bundle: .localizedModule)
    }
}
