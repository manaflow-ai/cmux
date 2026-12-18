import AppKit
import CmuxNextDesign

/// What a saved page image (the next launch's first frame, `AgentPaneLaunchImages`) draws where
/// the page itself is clear.
///
/// A page whose background is opaque (an opaque window) is flattened over that color, so its JPEG
/// never turns the clear pixels white and flashes over a dark pane. A page that is transparent
/// (the New Tab page, or any page over a see-through window or a background image) keeps its
/// clear pixels: the window's backdrop, which paints its art from a snapshot in the first frame,
/// shows through the image as it shows through the live page. Flattening it painted the solid
/// theme color over the art until the live page drew.
enum PageImageBackground {
    /// Whether `color` hides what is under it (an opaque window), so a page drawn over it needs no alpha.
    static func isOpaque(_ color: ThemeRGB) -> Bool { color.alpha >= 1 }

    /// The picture a pane may draw for its page until the live page paints, or nil when there is none.
    ///
    /// A picture that cannot keep the page's clear pixels (a Chromium capture is a JPEG with no
    /// alpha, `PageWebView.snapshotKeepsClearAreas`) shows those pixels black. A page that paints an
    /// opaque background of its own (`pageIsOpaque`: an opaque window, or a surface background that
    /// hides the window) has no clear pixels, so its picture still covers. A page that is clear
    /// anywhere (a glass, frosted or see-through window, or a background image) has them: its picture
    /// is no cover at all, and the pane shows its loading state on the window's own backdrop instead.
    /// Leo, 2026-10-26: "on restarting after an update/maybe in general, we dont wanna see a black
    /// background on the agent chat".
    ///
    /// - Parameters:
    ///   - page: The picture; nil when none was taken.
    ///   - color: The color the pane shows under the page, which an opaque one is flattened over.
    ///   - pageIsOpaque: Whether the page paints an opaque background of its own.
    ///   - keepsClearAreas: Whether the picture keeps the page's clear pixels (it has alpha).
    /// Whether a saved `image` may stand in for its page: it keeps clear pixels (it has alpha), or
    /// the page paints an opaque background so it has none to lose (``cover(_:color:pageIsOpaque:keepsClearAreas:)``).
    @MainActor
    static func covers(_ image: NSImage, pageIsOpaque: Bool) -> Bool {
        pageIsOpaque || image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.keepsClearPixels == true
    }

    /// The picture a pane may draw for its page (the rule above ``covers(_:pageIsOpaque:)``), drawn into a bitmap of
    /// its own off the main actor (``drawn(_:over:)``), with whether the main thread drew it after all (it is counted,
    /// ``PagePictureCounts``); nil when no picture can stand in for the page.
    @MainActor
    static func cover(_ page: NSImage?, color: ThemeRGB, pageIsOpaque: Bool, keepsClearAreas: Bool) async -> (image: NSImage, drawnOnMain: Bool)? {
        guard let page, keepsClearAreas || pageIsOpaque,
              let encoded = page.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let drawn = await drawnOffMain(encoded, over: color)
        return (NSImage(cgImage: drawn.image, size: page.size), drawn.onMain)
    }

    /// ``drawn(_:over:)`` on a thread of the concurrent pool, never the caller's.
    @concurrent
    private nonisolated static func drawnOffMain(_ image: CGImage, over color: ThemeRGB) async -> (image: CGImage, onMain: Bool) {
        drawn(image, over: color)
    }

    /// `image` drawn over `color` when `color` is opaque (the page's clear pixels take it); `image` itself, clear
    /// pixels kept, when it is not (the window's backdrop shows through, as it does through the live page).
    @MainActor
    static func flattened(_ image: CGImage, over color: ThemeRGB) -> CGImage {
        guard isOpaque(color), image.width > 0, image.height > 0,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(color.cgColor)
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage() ?? image
    }

    /// `page` drawn over `background` (what the window shows under it, stretched to the page's pixel size), alpha kept
    /// where the background itself is see-through: a hover card's picture of a chat over a glass or picture ground
    /// (``AgentPaneView/cardPicture(maxPixelWidth:)``). Any thread.
    nonisolated static func laid(_ page: CGImage, over background: CGImage) -> CGImage {
        guard page.width > 0, page.height > 0,
              let context = CGContext(data: nil, width: page.width, height: page.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return page }
        let bounds = CGRect(x: 0, y: 0, width: page.width, height: page.height)
        context.interpolationQuality = .high
        context.draw(background, in: bounds)
        context.draw(page, in: bounds)
        return context.makeImage() ?? page
    }

    /// Composites a hover-card `shot` over `under` (for translucent/wallpaper panes) or flattens it over `ground`.
    /// Returns nil when a translucent pane's capture holds no visible painted pixels, avoiding bare wallpaper thumbnails.
    @MainActor
    static func card(_ shot: CGImage, ground: ThemeRGB, under: Task<CGImage?, Never>?) async -> CGImage? {
        if let under {
            let visible = await Task.detached(priority: .userInitiated) { hasVisibleContent(shot) }.value
            guard visible else { return nil }
            if let background = await under.value {
                return await Task.detached(priority: .userInitiated) { laid(shot, over: background) }.value
            }
        }
        return flattened(shot, over: ground)
    }

    /// Whether `page` itself holds visible painted pixels (non-transparent UI over a clear page, or non-flat
    /// luminance detail on an opaque page). Checked before laying a page capture over the window's wallpaper,
    /// so an unpainted/clear Chromium capture never turns into a bare wallpaper thumbnail that fools blank detection.
    nonisolated static func hasVisibleContent(_ page: CGImage) -> Bool {
        guard page.width > 0, page.height > 0 else { return false }
        let side = 64
        let count = side * side
        var rgba = [UInt8](repeating: 0, count: count * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.clear(CGRect(x: 0, y: 0, width: side, height: side))
            context.interpolationQuality = .high
            context.draw(page, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        var visible = 0
        for index in stride(from: 0, to: rgba.count, by: 4) where rgba[index + 3] > 8 {
            visible += 1
        }
        // Fewer than 6 visible cells: an unpainted transparent page.
        guard visible >= 6 else { return false }
        // Clear background with drawn UI over it: painted content is present.
        if visible < (count * 95) / 100 { return true }
        // Mostly opaque capture: require real luminance detail (same delta as ThumbnailStats).
        var luma = [UInt8]()
        luma.reserveCapacity(count)
        for index in stride(from: 0, to: rgba.count, by: 4) {
            let y = (Int(rgba[index]) * 77 + Int(rgba[index + 1]) * 150 + Int(rgba[index + 2]) * 29) >> 8
            luma.append(UInt8(clamping: y))
        }
        let ground = Int(luma.sorted()[count / 2])
        let detail = luma.reduce(0) { $0 + (abs(Int($1) - ground) > 12 ? 1 : 0) }
        return detail >= 6
    }

    /// `image` drawn into a bitmap of its own at its pixel size: over `color` when `color` is opaque (the page's clear
    /// pixels take it), its clear pixels kept when the page is transparent (`color` with alpha below 1; the window's
    /// backdrop shows through, as it does through the live page). `onMain` says whether the main thread drew it.
    ///
    /// Always a new bitmap, never `image` itself. An engine hands its picture over encoded (Chromium: a JPEG), and an
    /// encoded picture decodes where it is first drawn, which for a layer's contents is the main thread. The decode,
    /// the color match and the copy of a full window's page took 50 to 170 ms there (24 of 128 stalls while chats
    /// opened, 2026-12-07), so this runs on any thread but the main one
    /// (``cover(_:color:pageIsOpaque:keepsClearAreas:)``).
    nonisolated static func drawn(_ image: CGImage, over color: ThemeRGB) -> (image: CGImage, onMain: Bool) {
        let onMain = Thread.isMainThread, opaque = color.alpha >= 1
        // Alpha only where there are clear pixels to keep: a picture without any stays one (it is saved as a JPEG).
        let alpha: CGImageAlphaInfo = opaque || !image.keepsClearPixels ? .noneSkipLast : .premultipliedLast
        guard image.width > 0, image.height > 0,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: alpha.rawValue) else { return (image, onMain) }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if opaque {
            context.setFillColor(color.cgColor)
            context.fill(bounds)
        } else {
            context.clear(bounds) // the picture's clear pixels stay clear, whatever the new bitmap held
        }
        context.draw(image, in: bounds)
        return (context.makeImage() ?? image, onMain)
    }
}
