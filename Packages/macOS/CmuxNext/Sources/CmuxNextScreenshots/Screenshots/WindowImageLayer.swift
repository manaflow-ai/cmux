package import AppKit
package import CmuxNextCompat

package typealias WindowImageClip = CmuxNextCompat.WindowImageClip
package typealias WindowImageLayer = CmuxNextCompat.WindowImageLayer

nonisolated extension WindowImageLayer {
    /// What a mask paints: an opaque mid gray, the same in light and dark windows.
    package static var maskColor: CGColor { CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1) }
    /// The two colors of ``notCaptured(_:)``'s stripes, the same in light and dark windows.
    package static var notCapturedColors: (CGColor, CGColor) {
        (CGColor(srgbRed: 0.42, green: 0.42, blue: 0.42, alpha: 1), CGColor(srgbRed: 0.62, green: 0.62, blue: 0.62, alpha: 1))
    }

    /// A Chromium page's layers, bottom first: its docked DevTools (Chromium's image of them, or
    /// ``notCaptured(_:)`` stripes without one), then the page's own image in its own area, or stripes
    /// when Chromium gave none (its renderer waits in an alert, a confirm, a prompt or Leave site: the
    /// window's own pixels there are blank, a black page, while the screen shows the page behind the
    /// dialog). DevTools go first: in device mode they take the whole view and the page sits inside them.
    ///
    /// - Parameters:
    ///   - image: Chromium's image of the page, the size of the page's own area; nil when it gave none.
    ///   - rect: The page's own area in window coordinates (beside docked DevTools, only its part).
    ///   - holes: Where the page window shows the window instead (window coordinates).
    ///   - clip: The page window's shape (window coordinates), for the page's image only; nil for none.
    ///   - devTools: The docked DevTools' area (window coordinates) and Chromium's image of them;
    ///     nil with none docked.
    /// - Returns: The layers to paint.
    package static func chromiumPage(_ image: CGImage?, _ rect: NSRect, holes: [NSRect] = [], clip: CGPath? = nil,
                                     devTools: (area: NSRect, image: CGImage?)? = nil) -> [WindowImageLayer] {
        let shape = WindowImageClip(clip)
        var layers: [WindowImageLayer] = []
        if let devTools {
            // Not the page window's clip: it is worked out from the page's own area, so it holds no
            // part of DevTools beside the page and would cut their whole image away.
            layers.append(devTools.image.map { .page($0, devTools.area) } ?? .notCaptured(devTools.area))
        }
        layers.append(image.map { .page($0, rect, holes: holes, clip: shape) } ?? .notCaptured(rect))
        return layers
    }

    /// `base` (an image of `window`) with `layers` painted over it, bottom first; nil without layers.
    @MainActor
    package static func composite(base: CGImage, window: NSWindow, layers: [WindowImageLayer]) -> CGImage? {
        composite(base: base, windowSize: window.frame.size, layers: layers)
    }

    /// ``composite(base:windowSize:layers:)`` off the caller's actor: a full-resolution redraw of
    /// the window (an agent's `cmux window screenshot` must not stall the main thread).
    @concurrent
    package static func compositedOffMain(base: CGImage, windowSize: CGSize, layers: [WindowImageLayer]) async -> CGImage? {
        composite(base: base, windowSize: windowSize, layers: layers)
    }

    /// `base` (an image of a window `size` points large) with `layers` painted over it, bottom
    /// first; nil without layers. Any thread.
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)

    package static func composite(base: CGImage, windowSize size: CGSize, layers: [WindowImageLayer]) -> CGImage? {
        guard !layers.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let width = base.width
        let height = base.height
        // sRGB, the space the written PNG is tagged with.
        guard let space = Self.srgbSpace,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let scaleX = CGFloat(width) / size.width
        let scaleY = CGFloat(height) / size.height
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(base, in: whole)
        context.interpolationQuality = .high
        for layer in layers {
            switch layer {
            case .page(let image, let rect, let holes, let clip):
                // Window coordinates and the bitmap both have a bottom-left origin.
                func pixels(_ rect: NSRect) -> CGRect {
                    CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
                }
                let area = pixels(rect)
                guard area.width > 0, area.height > 0 else { continue }
                context.saveGState()
                if let clip {
                    let shape = clip.path(scaleX: scaleX, scaleY: scaleY)
                    guard !shape.boundingBoxOfPath.isEmpty else {
                        context.restoreGState()
                        continue
                    }
                    context.addPath(shape)
                    context.clip()
                }
                if !holes.isEmpty {
                    let holed = CGMutablePath()
                    holed.addRect(area)
                    for hole in holes { holed.addRect(pixels(hole)) }
                    context.addPath(holed)
                    context.clip(using: .evenOdd)
                }
                context.draw(image, in: area)
                context.restoreGState()
            case .window(let image):
                context.draw(image, in: whole)
            case .mask(let rect):
                let area = CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
                guard area.width > 0, area.height > 0 else { continue }
                let left = (area.minX - 1).rounded(.down), bottom = (area.minY - 1).rounded(.down)
                let pixels = CGRect(x: left, y: bottom, width: (area.maxX + 1).rounded(.up) - left,
                                    height: (area.maxY + 1).rounded(.up) - bottom).intersection(whole)
                guard !pixels.isEmpty else { continue }
                context.saveGState()
                context.setShouldAntialias(false)
                context.setBlendMode(.copy)
                context.setFillColor(maskColor)
                context.fill(pixels)
                context.restoreGState()
            case .notCaptured(let rect):
                let area = CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
                    .intersection(whole)
                guard !area.isNull, area.width > 0, area.height > 0 else { continue }
                context.saveGState()
                context.clip(to: area)
                let (dark, light) = notCapturedColors
                context.setFillColor(light)
                context.fill(area)
                // Stripes at 45 degrees, 12 px wide, one every 24 px along the edge.
                context.setStrokeColor(dark)
                context.setLineWidth(12)
                var x = area.minX - area.height
                while x < area.maxX {
                    context.move(to: CGPoint(x: x, y: area.minY))
                    context.addLine(to: CGPoint(x: x + area.height, y: area.maxY))
                    x += 24
                }
                context.strokePath()
                context.restoreGState()
            }
        }
        return context.makeImage()
    }
}
