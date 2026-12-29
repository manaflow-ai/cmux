#if canImport(AppKit)
package import AppKit

/// A page window's clip shape in window coordinates (``WindowImageLayer/page(_:_:holes:clip:)``),
/// held as its path elements: a `CGPath` is not `Sendable`, and the redraw runs off the main actor.
package nonisolated struct WindowImageClip: Sendable {
    enum Element: Sendable {
        case move(CGPoint)
        case line(CGPoint)
        case quad(CGPoint, CGPoint)
        case curve(CGPoint, CGPoint, CGPoint)
        case close
    }

    let elements: [Element]

    /// Nil for no clip (the page shows as a plain rectangle).
    package init?(_ path: CGPath?) {
        guard let path else { return nil }
        var elements: [Element] = []
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let points = element.points
            switch element.type {
            case .moveToPoint: elements.append(.move(points[0]))
            case .addLineToPoint: elements.append(.line(points[0]))
            case .addQuadCurveToPoint: elements.append(.quad(points[0], points[1]))
            case .addCurveToPoint: elements.append(.curve(points[0], points[1], points[2]))
            case .closeSubpath: elements.append(.close)
            @unknown default: break
            }
        }
        self.elements = elements
    }

    /// The shape scaled by `scaleX` and `scaleY` (window points to image pixels).
    package func path(scaleX: CGFloat, scaleY: CGFloat) -> CGPath {
        func scaled(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x * scaleX, y: point.y * scaleY) }
        let path = CGMutablePath()
        for element in elements {
            switch element {
            case .move(let point): path.move(to: scaled(point))
            case .line(let point): path.addLine(to: scaled(point))
            case .quad(let control, let point): path.addQuadCurve(to: scaled(point), control: scaled(control))
            case .curve(let first, let second, let point):
                path.addCurve(to: scaled(point), control1: scaled(first), control2: scaled(second))
            case .close: path.closeSubpath()
            }
        }
        return path
    }
}

/// What ``composite(base:window:layers:)`` paints over a window's base image,
/// bottom first: the page images and child-window images the window server
/// leaves out of a window capture (`debug.window_snapshot`,
/// `cmux window|pane|tab screenshot`).
package nonisolated enum WindowImageLayer: Sendable {
    /// A page image filling a rectangle in window coordinates, except
    /// `holes` (window coordinates), where the page window is cut out, and
    /// only inside `clip` (window coordinates) when there is one: the page
    /// window's mask (a pane's rounded clip, or the part of a pane a docked
    /// column leaves uncovered).
    case page(CGImage, NSRect, holes: [NSRect] = [], clip: WindowImageClip? = nil)
    /// A window server image of child windows, the size of the window.
    case window(CGImage)
    /// An opaque ``maskColor`` fill over a rectangle in window coordinates, widened to whole
    /// pixels and one more on each side, so no pixel of what it covers shows at its edge
    /// (an agent's capture of a browser page or chat, `ScreenshotMask`).
    case mask(NSRect)
    /// Docked DevTools Chromium gave no image of (a rectangle in window coordinates): diagonal
    /// stripes, so the image says the area was not captured instead of showing it blank, as if
    /// DevTools drew nothing there.
    case notCaptured(NSRect)
}
#endif
