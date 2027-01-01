public import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Where Copy Page URL writes (NSPasteboard in the app, a fake in tests).
public protocol PageURLPasteboard: AnyObject {
    /// Replaces the contents with `url` as a URL and as plain text.
    func writePageURL(_ url: URL)
}

extension NSPasteboard: PageURLPasteboard {
    public func writePageURL(_ url: URL) {
        clearContents()
        writeObjects([url as NSURL])
        setString(url.absoluteString, forType: .string)
    }
}

extension BrowserChromeView {
    /// Copy Page URL (Cmd-Shift-C): the page's full URL, as URL and as text
    /// (never the omnibar's elided display). False when the page has none.
    @discardableResult
    public func copyPageURL(to pasteboard: any PageURLPasteboard = NSPasteboard.general) -> Bool {
        guard let url = tab.state.url else { return false }
        pasteboard.writePageURL(url)
        return true
    }
}

/// Where the page menu's copy rows write: a link (``PageURLPasteboard``),
/// text, an image. NSPasteboard in the app, a fake in tests.
public protocol BrowserPasteboard: PageURLPasteboard {
    /// Replaces the contents with `text`.
    func writeText(_ text: String)
    /// Replaces the contents with `image` (and its address as a URL for web sources).
    func writeImage(_ image: NSImage, source: URL)
}

extension NSPasteboard: BrowserPasteboard {
    public func writeText(_ text: String) {
        clearContents()
        setString(text, forType: .string)
    }

    public func writeImage(_ image: NSImage, source: URL) {
        clearContents()
        if let item = Self.imagePasteboardItem(image, source: source) {
            writeObjects([item])
        } else {
            writeObjects([image])
        }
    }

    /// One pasteboard item for a copied browser image: both PNG and TIFF data so every paste target
    /// reads valid image bytes cleanly, plus `.URL` for `http(s)` addresses only (never `.fileURL`,
    /// `data:`, or `blob:`).
    public static func imagePasteboardItem(_ image: NSImage, source: URL) -> NSPasteboardItem? {
        let bitmap = image.representations.compactMap { $0 as? NSBitmapImageRep }.first
        let tiff = bitmap?.tiffRepresentation ?? image.tiffRepresentation
        let png = pngData(for: image, bitmap: bitmap, tiff: tiff)
        guard png != nil || tiff != nil else { return nil }
        let item = NSPasteboardItem()
        if let png { item.setData(png, forType: .png) }
        if let tiff { item.setData(tiff, forType: .tiff) }
        if let scheme = source.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            item.setString(source.absoluteString, forType: .URL)
        }
        return item
    }

    private static func pngData(for image: NSImage, bitmap: NSBitmapImageRep?, tiff: Data?) -> Data? {
        if let png = bitmap?.representation(using: .png, properties: [:]) { return png }
        if let tiff, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { return png }
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
