public import AppKit
import CmuxNextCompat
public import CmuxNextDesignTokens
import CmuxNextCompat
public import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The picture cmux shows for ``BackdropSelection/desktop``: the file macOS reports for the
/// screen when it is a readable picture, else what the desktop shows without one.
///
/// `NSWorkspace.desktopImageURL(for:)` can name a file that is gone (a deleted picture in `/tmp`),
/// a folder macOS rotates through, a `.madesktop` description or an aerial with no still. Each
/// resolves here to a decodable file, so the Settings tile and the window never show a broken
/// image: a missing file becomes a picture of the desktop's fill color, which is what macOS
/// draws behind a missing picture.
///
/// A folder macOS shuffles through (the wallpaper store's `imageFolder` choice, ``storeFolder``)
/// turns through every picture in it as often as macOS shuffles it (``shuffle``), never only its
/// first by name: macOS writes no record of which file it shows now, so the turn is cmux's own,
/// on the same clock. The store's folder wins over a folder `NSWorkspace` reports around it
/// (macOS reports the parent of a folder set without a trailing slash); a single file macOS
/// reports (another app's still, such as Idlesse's while it runs) shows as is.
///
/// ```swift
/// let url = DesktopPicture(screen: NSScreen.main).resolvedURL()
/// ```
public nonisolated struct DesktopPicture: Sendable {
    /// The URL macOS reports for the screen; nil when it reports none.
    public let reportedURL: URL?
    /// The sRGB color macOS fills the desktop with around (or instead of) the picture, 0...1.
    public let fill: (red: Double, green: Double, blue: Double)
    /// Where the fill-color picture is written.
    public let fallbackFolder: URL
    /// How macOS places the picture on the screen (Fill, Fit, Stretch or Center).
    public let fit: BackdropArtFit
    /// The files the wallpaper store's desktop choice names (``DesktopStoreChoice/files``): which
    /// file of a reported folder shows now.
    let named: [URL]
    /// The folder the wallpaper store's desktop choice shuffles through (``DesktopStoreChoice/folder``).
    let storeFolder: URL?
    /// How often macOS shuffles that folder (``DesktopStoreChoice/shuffle``).
    let shuffle: BackdropRotation

    /// A desktop picture from explicit values (tests).
    /// - Parameters:
    ///   - reportedURL: The URL macOS reports.
    ///   - fillColor: The desktop fill color; nil for a neutral grey.
    ///   - fallbackFolder: The folder for the fill-color picture.
    ///   - fit: How macOS places the picture.
    ///   - named: The files the wallpaper store names for the desktop.
    ///   - storeFolder: The folder the store's desktop choice shuffles through.
    ///   - shuffle: How often macOS shuffles it.
    public init(reportedURL: URL?, fillColor: NSColor?, fallbackFolder: URL, fit: BackdropArtFit = .fill, named: [URL] = [],
                storeFolder: URL? = nil, shuffle: BackdropRotation = .daily) {
        self.reportedURL = reportedURL
        let color = fillColor?.usingColorSpace(.sRGB)
        fill = color.map { (Double($0.redComponent), Double($0.greenComponent), Double($0.blueComponent)) } ?? (0.18, 0.19, 0.21)
        self.fallbackFolder = fallbackFolder
        self.fit = fit
        self.named = named
        self.storeFolder = storeFolder
        self.shuffle = shuffle
    }

    /// The current desktop picture of `screen`, read from `NSWorkspace`. Both reads wait on the
    /// WindowServer, so call it off the main thread (``DesktopWallpaperWatch`` reads on its queue).
    /// - Parameters:
    ///   - screen: The screen; nil for no screen (the fill-color picture).
    ///   - named: The files the wallpaper store names for its desktop (a rotation's current one).
    ///   - storeFolder: The folder the store's desktop choice shuffles through.
    ///   - shuffle: How often macOS shuffles it.
    public init(screen: NSScreen?, named: [URL] = [], storeFolder: URL? = nil, shuffle: BackdropRotation = .daily) {
        let workspace = NSWorkspace.shared
        let options = screen.flatMap { workspace.desktopImageOptions(for: $0) }
        self.init(reportedURL: screen.flatMap { workspace.desktopImageURL(for: $0) },
                  fillColor: options?[.fillColor] as? NSColor,
                  fallbackFolder: Self.defaultFallbackFolder,
                  fit: BackdropArtFit(imageScaling: (options?[.imageScaling] as? NSNumber)?.intValue,
                                      allowClipping: (options?[.allowClipping] as? NSNumber)?.boolValue),
                  named: named, storeFolder: storeFolder, shuffle: shuffle)
    }

    /// The current desktop picture of `screen` with what the wallpaper store's `choice` adds.
    init(screen: NSScreen?, choice: DesktopStoreChoice?) {
        self.init(screen: screen, named: choice?.files ?? [], storeFolder: choice?.folder, shuffle: choice?.shuffle ?? .daily)
    }

    private static var defaultFallbackFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "cmux", isDirectory: true)
            .appendingPathComponent("desktop-picture", isDirectory: true)
    }

    /// A decodable picture file for the desktop, in light or `dark`.
    /// - Parameters:
    ///   - dark: Whether the app is in the dark appearance (a dynamic wallpaper's frame).
    ///   - date: Now (which picture of a shuffled folder shows).
    ///   - calendar: The local clock the shuffle turns on.
    /// - Returns: The reported picture, the picture of a shuffled folder for `date`, the wallpaper
    ///   a `.madesktop` describes, or a picture of the fill color; nil only when none can be written.
    public func resolvedURL(dark: Bool = false, at date: Date = Date(), calendar: Calendar = .current) -> URL? {
        shown(dark: dark, at: date, calendar: calendar).url
    }

    /// ``resolvedURL(dark:at:calendar:)`` and, for a shuffled folder, when its next picture turns.
    func shown(dark: Bool, at date: Date = Date(), calendar: Calendar = .current) -> (url: URL?, nextTurn: Date?) {
        if let folder = shuffledFolder, let file = Self.shuffled(in: folder, named: named, every: shuffle, at: date, calendar: calendar) {
            return (file, shuffle.nextTurn(after: date, calendar: calendar))
        }
        if let reportedURL, let url = Self.picture(at: reportedURL, dark: dark) { return (url, nil) }
        return (fillPicture(), nil)
    }

    /// The folder the desktop shuffles through: the store's when macOS reports it, a folder around
    /// it (its parent, for a folder set without a trailing slash) or nothing; else the folder macOS
    /// reports. Nil when macOS reports a file: that file is what the desktop shows.
    private var shuffledFolder: URL? {
        let reported = reportedURL.flatMap { $0.isFileURL ? $0 : nil }
        if let reported, !Self.isFolder(reported) { return nil }
        if let storeFolder, Self.isFolder(storeFolder) {
            guard let reported else { return storeFolder }
            let store = storeFolder.standardizedFileURL.resolvingSymlinksInPath().path
            let around = reported.standardizedFileURL.resolvingSymlinksInPath().path
            if store == around || store.hasPrefix(around.hasSuffix("/") ? around : around + "/") { return storeFolder }
        }
        return reported
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.checked.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The picture of `folder` that shows at `date`: the file the store names in it when it names
    /// one (``DesktopStoreChoice/shownFiles(in:named:)``), else its pictures by name, turned
    /// `every` period (``BackdropRotation/index(count:on:calendar:)``): each shows once before any
    /// repeats. A file that does not decode passes the turn to the next one.
    static func shuffled(in folder: URL, named: [URL], every rotation: BackdropRotation, at date: Date, calendar: Calendar) -> URL? {
        if let file = DesktopStoreChoice.shownFiles(in: folder, named: named).lazy.compactMap({ decodable($0) }).first { return file }
        let entries = (try? FileManager.checked.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        var files = entries.filter(isPictureName)
        // A folder with no pictures of its own is the parent macOS reports for a folder set without
        // a trailing slash (Idlesse restores it so): its subfolders' pictures are the rotation, so it
        // still turns when the wallpaper store can't be read.
        if files.isEmpty {
            files = entries.filter(isFolder).flatMap { sub in
                ((try? FileManager.checked.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []).filter(isPictureName)
            }
        }
        files.sort { ($0.deletingLastPathComponent().lastPathComponent, $0.lastPathComponent) < ($1.deletingLastPathComponent().lastPathComponent, $1.lastPathComponent) }
        guard let start = rotation.index(count: files.count, on: date, calendar: calendar) else { return nil }
        return (0..<files.count).lazy.compactMap { decodable(files[(start + $0) % files.count]) }.first
    }

    /// Whether a file's name is a picture's (its type conforms to an image), so a folder's turn
    /// counts only its pictures and decodes only the one it shows.
    private static func isPictureName(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    /// `url` when it is a picture or video that decodes, or the still a macOS wallpaper
    /// description names.
    private static func picture(at url: URL, dark: Bool) -> URL? {
        guard url.isFileURL else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return nil }
        // A folder was turned by ``shown(dark:at:calendar:)``; one with no picture shows the fill color.
        if isFolder.boolValue { return nil }
        if url.pathExtension.lowercased() == "madesktop" || url.path.contains("/Desktop Pictures/") {
            if let still = BackdropSelection.system(path: url.path).imageURL(for: dark ? .dark : .light), let file = decodable(still) {
                return file
            }
        }
        return decodable(url)
    }

    private static func decodable(_ url: URL) -> URL? {
        if AppleWallpapers.isVideo(url.path) { return FileManager.default.isReadableFile(atPath: url.path) ? url : nil }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
              CGImageSourceGetType(source) != nil else { return nil }
        return url
    }

    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// A small PNG of the fill color, written once per color.
    private func fillPicture() -> URL? {
        let channel = { (value: Double) in UInt8((min(max(value, 0), 1) * 255).rounded()) }
        let hex = HexEncoding.lowercase([channel(fill.red), channel(fill.green), channel(fill.blue)])
        let file = fallbackFolder.appendingPathComponent("fill-\(hex).png")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let width = 320, height = 200
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: Self.srgbSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(srgbRed: fill.red, green: fill.green, blue: fill.blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        try? FileManager.default.createDirectory(at: fallbackFolder, withIntermediateDirectories: true)
        let partial = fallbackFolder.appendingPathComponent(UUID().uuidString + ".partial")
        guard let destination = CGImageDestinationCreateWithURL(partial as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: partial)
            return nil
        }
        if (try? FileManager.default.moveItem(at: partial, to: file)) == nil {
            try? FileManager.default.removeItem(at: partial)
        }
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
}
