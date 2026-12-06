import AppKit
public import CoreGraphics
public import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Copy Picture in Annotate Page (CMUX-2261): a box (its menu row, or P over it), the last area drawn
/// in Region mode (P), or the visible page (Shift-P), cut from cmux's own capture of the page as shown
/// (without design mode's outlines), framed on a backdrop with rounded corners and a shadow, and put on
/// the clipboard as PNG. The page asks with a `type: "picture"` message through design mode's handler;
/// the cut, the frame and the encoding run off the main thread.
public nonisolated struct BrowserPagePicture {
    public nonisolated init() {}
    /// What the page asked for: `rect` in viewport points, the viewport `viewportWidth` points wide.
    public struct Request: Equatable, Sendable {
        public let rect: CGRect
        public let viewportWidth: Double
    }

    /// The request in `message`, a design mode message; nil when it is no picture request.
    public static func request(_ message: Data) -> Request? {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any], object["type"] as? String == "picture" else { return nil }
        let numbers = ["x", "y", "width", "height", "viewport"].compactMap { (object[$0] as? NSNumber)?.doubleValue }
        guard numbers.count == 5, numbers.allSatisfy(\.isFinite), numbers[2] >= 1, numbers[3] >= 1, numbers[4] >= 1 else { return nil }
        return Request(rect: CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]), viewportWidth: numbers[4])
    }

    /// The backdrop's two colors, top left to bottom right (sRGB). The picture leaves cmux, so its
    /// colors are its own, not the theme's.
    static let backdrop: (CGColor, CGColor) = (CGColor(srgbRed: 0.33, green: 0.45, blue: 0.95, alpha: 1), // colour-allow: exported picture
                                                CGColor(srgbRed: 0.62, green: 0.38, blue: 0.93, alpha: 1)) // colour-allow: as above

    /// `request`'s part of `image` (the page as shown), framed: a margin of 6% of its longer side (32 to
    /// 128 points), corners of 10 points and a soft shadow, on the backdrop. Nil when the part is empty.
    public static func framed(_ image: CGImage, _ request: Request) -> CGImage? {
        let scale = Double(image.width) / request.viewportWidth
        let cut = CGRect(x: request.rect.minX * scale, y: request.rect.minY * scale,
                         width: request.rect.width * scale, height: request.rect.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !cut.isNull, cut.width >= 1, cut.height >= 1, let part = image.cropping(to: cut) else { return nil }
        let margin = (min(max(max(cut.width, cut.height) * 0.06, 32 * scale), 128 * scale)).rounded()
        let size = CGSize(width: cut.width + margin * 2, height: cut.height + margin * 2)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: [backdrop.0, backdrop.1] as CFArray, locations: [0, 1]) else { return nil }
        // Core Graphics' origin is the bottom left: the gradient runs from the top left corner.
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
        let frame = CGRect(x: margin, y: margin, width: cut.width, height: cut.height)
        let corners = CGPath(roundedRect: frame, cornerWidth: 10 * scale, cornerHeight: 10 * scale, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -6 * scale), blur: 28 * scale, color: CGColor(gray: 0, alpha: 0.35)) // colour-allow: the exported picture's shadow
        context.addPath(corners)
        context.setFillColor(CGColor(gray: 1, alpha: 1)) // colour-allow: fills under a transparent page, in the exported picture
        context.fillPath()
        context.restoreGState()
        context.addPath(corners)
        context.clip()
        context.draw(part, in: frame)
        return context.makeImage()
    }

    /// `image` as PNG.
    public static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Handles `message` from `page` when it asks for a picture (``copy(_:from:to:)``). False for any other message.
    @MainActor
    public static func handle(_ message: Data, from page: any BrowserTab) -> Bool {
        guard let request = request(message) else { return false }
        Task { [weak page] in
            guard let page else { return }
            await copy(request, from: page)
        }
        return true
    }

    /// Captures `page` as shown, frames `request`'s part off the main thread, puts it on `pasteboard`
    /// and tells the page (its "Copied" badge); a beep when the page could not be drawn.
    /// - Returns: Whether the picture is on the pasteboard.
    @MainActor @discardableResult
    static func copy(_ request: Request, from page: any BrowserTab, to pasteboard: NSPasteboard = .general) async -> Bool {
        let shot = await page.designModeSnapshot()
        let picture = if let shot { await Task.detached(priority: .userInitiated) { framed(shot, request).flatMap(BrowserPagePicture.png) }.value } else { Data?.none }
        if let picture {
            pasteboard.clearContents()
            pasteboard.setData(picture, forType: .png)
        } else {
            NSSound.beep()
        }
        _ = try? await page.evaluate("globalThis.__cmuxDesignMode?.pictureCopied(\(picture != nil)); true", world: .isolated, gesture: .cmux)
        return picture != nil
    }
}
