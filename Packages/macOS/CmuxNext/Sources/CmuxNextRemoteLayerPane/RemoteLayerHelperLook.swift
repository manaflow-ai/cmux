public import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A helper's name and icon as the person knows it: an app's own (its bundle's display name and icon), else the
/// executable's file name and no icon. The approval card leads with it, and the pane's tab shows the icon.
public nonisolated struct RemoteLayerHelperLook: Sendable, Equatable {
    public let name: String
    /// The app's icon as a 64-pixel PNG; nil for a bare executable.
    public let iconPNG: Data?

    /// Reads `path`'s look off the main thread (an app's Info.plist and icon files).
    @concurrent public static func read(path: String) async -> RemoteLayerHelperLook {
        let bundle = path.hasSuffix(".app") ? Bundle(path: path) : nil
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let named = ["CFBundleDisplayName", "CFBundleName"].lazy.compactMap { bundle?.object(forInfoDictionaryKey: $0) as? String }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return RemoteLayerHelperLook(name: named ?? (file.isEmpty ? path : file), iconPNG: bundle == nil ? nil : icon(path: path))
    }

    /// The app `path` is: an app bundle itself, or the executable in one's `Contents/MacOS` (a running app's code
    /// reads as either); nil for any other file, such as a tool inside an app's other folders, which is not that app.
    public nonisolated static func app(containing path: String) -> String? {
        if path.hasSuffix(".app") { return path }
        let parts = (path as NSString).pathComponents
        guard parts.count > 4, parts[parts.count - 2] == "MacOS", parts[parts.count - 3] == "Contents",
              parts[parts.count - 4].hasSuffix(".app") else { return nil }
        return NSString.path(withComponents: Array(parts.dropLast(3)))
    }

    /// `path`'s icon as ``iconPNG`` holds it (reads its files: off the main thread, but for a DEBUG scene).
    static func icon(path: String) -> Data? { png(NSWorkspace.shared.icon(forFile: path)) }

    /// The tab's icon (16 points at 2x) from ``iconPNG``.
    public var tabImage: CGImage? {
        guard let iconPNG, let source = CGImageSourceCreateWithData(iconPNG as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// `image` drawn at 64 by 64 pixels, as PNG.
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static func png(_ image: NSImage) -> Data? {
        let side = 64
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: Self.srgbSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let drawn = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, drawn, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
