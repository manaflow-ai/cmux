import AppKit
import CmuxNextBrowserImport
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons
import Observation

/// The onboarding page's icons as `data:` PNGs: agent marks, browser app icons, profile pictures,
/// the helper app's icon and the grant icons. Each is drawn once per window, off the main thread
/// (disk reads and PNG encoding); until it lands the page keeps the icon's place empty. Observable:
/// a state read that found an icon missing reads again once it lands.
@MainActor
@Observable
final class OnboardingPageImages {
    typealias Image = OnboardingPageState.Image

    private static let maxDrawn = 64
    private var drawn: [String: Image] = [:]
    @ObservationIgnored private var drawnOrder: [String] = []
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var installedBrowserCache: [String: URL?] = [:]
    @ObservationIgnored private let grantIcons = ComputerUseGrantIcon.Cache()
    @ObservationIgnored private(set) var installedBrowserLookupCount = 0
    @ObservationIgnored private(set) var cachedBrowserURLReuseCount = 0

    /// Resolves the installed `.app` bundle for `browser` using the same bundle-id and
    /// `/Applications` + `~/Applications` lookup as `BrowserSourceDetector`; returns nil when
    /// only a leftover profile folder exists on disk.
    func installedBrowserURL(_ browser: ImportBrowser, appURL: URL?) -> URL? {
        if let appURL { return appURL }
        if let cached = installedBrowserCache[browser.rawValue] { return cached }
        installedBrowserLookupCount += 1
        let resolved = browser.bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
            ?? browser.appNames.lazy.compactMap(ImportEnvironment.applicationNamed).first
            ?? ImportEnvironment.applicationNamed(browser.displayName)
        installedBrowserCache[browser.rawValue] = resolved
        return resolved
    }

    /// The agent's mark (`AgentSignInSource.agentIcon`, a template image at 24 pt); the generic glyph without one.
    func agent(_ agent: OnboardingAgent, source: (any AgentSignInSource)?) -> Image? {
        let key = "agent:\(agent.id):\(agent.brand ?? "")"
        if let image = drawn[key] { return image }
        guard !pending.contains(key) else { return nil }
        let mark = source?.agentIcon(agent, side: 24)
        guard let image = mark ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil),
              let bitmap = Self.bitmap(image, side: 24) else { return nil }
        return encode(key, side: 24, template: mark == nil || image.isTemplate) { NSImage(cgImage: bitmap, size: .zero) }
    }

    /// The browser's app icon at 30 pt: its app, else one with its bundle id or app name, else the generic glyph.
    func browser(_ browser: ImportBrowser, appURL: URL?) -> Image? {
        let key = "browser:\(browser.rawValue):\(appURL?.path ?? "")"
        if let image = drawn[key] { return image }
        guard !pending.contains(key) else { return nil }
        let cachedInstalled = appURL == nil ? installedBrowserCache[browser.rawValue] : nil
        if cachedInstalled != nil { cachedBrowserURLReuseCount += 1 }
        let bundleIDs = browser.bundleIDs
        let appNames = browser.appNames
        let name = browser.displayName
        let generic = Self.bitmap(NSImage.icon(.browser, size: 30), side: 30)
        return encode(key, side: 30) {
            if let appURL { return NSWorkspace.shared.icon(forFile: appURL.path) }
            if let cachedInstalled {
                if let url = cachedInstalled { return NSWorkspace.shared.icon(forFile: url.path) }
                return generic.map { NSImage(cgImage: $0, size: .zero) }
            }
            for bundleID in bundleIDs {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                    return NSWorkspace.shared.icon(forFile: url.path)
                }
            }
            for candidate in appNames + [name] {
                if let url = ImportEnvironment.applicationNamed(candidate) {
                    return NSWorkspace.shared.icon(forFile: url.path)
                }
            }
            return generic.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    /// The profile's picture at 16 pt.
    func avatar(_ url: URL) -> Image? {
        let key = "avatar:\(url.path)"
        if let image = drawn[key] { return image }
        return encode(key, side: 16) { (try? Data(blockingContentsOf: url)).flatMap(NSImage.init(data:)) }
    }

    /// The helper app's icon at 96 pt (Computer Use's tile, ``ComputerUseAppIcon``), or cmux's own until the helper is found on disk.
    func helper(_ url: URL?) -> Image? {
        let key = "helper:\(url?.path ?? "")"
        if let image = drawn[key] { return image }
        guard !pending.contains(key) else { return nil }
        let fallback = Self.bitmap(NSApp.applicationIconImage, side: 96)
        return encode(key, side: 96) {
            guard let url, FileManager.checked.fileExists(atPath: url.path) else { return fallback.map { NSImage(cgImage: $0, size: .zero) } }
            return ComputerUseAppIcon.image(forApp: url)
        }
    }

    /// The grant's icon at ``ComputerUseGrantIcon/side``: System Settings' own, else its SF Symbol (tinted by the page).
    func grant(_ pane: ComputerUsePermissionPane) -> Image? {
        let key = "grant:\(pane.rawValue)"
        if let image = drawn[key] { return image }
        guard !pending.contains(key) else { return nil }
        pending.insert(key)
        let icons = grantIcons
        // task-owner: one off-main icon read per grant row, at most once per window; it only stores the image.
        Task { [weak self] in
            let look = await icons.load(pane)
            guard let self else { return }
            pending.remove(key)
            let side = ComputerUseGrantIcon.side
            switch look {
            case .image(let cgImage):
                _ = encode(key, side: side) { NSImage(cgImage: cgImage, size: .zero) }
            case .symbol(let name):
                let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 40, weight: .regular))
                // At its own proportions, as large as the System Settings icon's tile beside it: drawn into the
                // square, `camera.viewfinder` (wider than tall) came out stretched and filled the whole side.
                guard let bitmap = symbol.flatMap({ Self.centered($0, side: side, fit: ComputerUseGrantIcon.symbolFit) })
                else { return }
                _ = encode(key, side: side, template: true) { NSImage(cgImage: bitmap, size: .zero) }
            }
        }
        return nil
    }

    /// Draws `make()` at `side` points (2x) off the main thread, keeps it under `key`, where an
    /// observing read finds it. Nil now; the drawn image on a later read.
    /// `template`: the page tints it (nil: the drawn image says).
    private func encode(_ key: String, side: CGFloat, template: Bool? = nil, _ make: @escaping @Sendable () -> NSImage?) -> Image? {
        if let image = drawn[key] { return image }
        guard pending.insert(key).inserted else { return nil }
        // task-owner: one off-main draw per icon key, at most once per window; it only stores the image.
        Task { [weak self] in
            let image = await Self.draw(make, side: side, template: template)
            guard let self else { return }
            pending.remove(key)
            guard let image else { return }
            if drawn[key] == nil {
                if drawnOrder.count >= Self.maxDrawn {
                    let evicted = drawnOrder.removeFirst()
                    drawn.removeValue(forKey: evicted)
                }
                drawnOrder.append(key)
            }
            drawn[key] = image
        }
        return nil
    }

    /// `image` at its own aspect ratio, scaled to fit a `fit`-point square and centered in a `side`-point one, as a
    /// bitmap at 2x, to draw off the main thread.
    private static func centered(_ image: NSImage, side: CGFloat, fit: CGFloat) -> CGImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(fit / size.width, fit / size.height)
        let drawn = NSSize(width: size.width * scale, height: size.height * scale)
        let canvas = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            image.draw(in: NSRect(x: (side - drawn.width) / 2, y: (side - drawn.height) / 2, width: drawn.width, height: drawn.height))
            return true
        }
        canvas.isTemplate = image.isTemplate
        return bitmap(canvas, side: side)
    }

    /// A main-actor image (a symbol, an agent mark) as a bitmap at `side` points (2x), to draw off the main thread.
    private static func bitmap(_ image: NSImage, side: CGFloat) -> CGImage? {
        var rect = NSRect(x: 0, y: 0, width: side * 2, height: side * 2)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    @concurrent nonisolated private static func draw(_ make: @Sendable () -> NSImage?, side: CGFloat, template: Bool?) async -> Image? {
        guard let image = make() else { return nil }
        let pixels = Int(side * 2)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .sourceOver, fraction: 1)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return Image(src: "data:image/png;base64," + png.base64EncodedString(), template: template ?? image.isTemplate)
    }
}
