public import AppKit
public import CmuxNextBrowserImport

/// The browsers on this Mac that cmux can import from, with their apps, in
/// offer order. The Import from Browser offer in the browser toolbar lists
/// these without reading browser files.
public nonisolated struct InstalledImportBrowsers: Sendable {
    /// The browsers people most often come from lead; the rest keep registry order.
    public static let leading: [ImportBrowser] = [.chrome, .edge, .firefox, .arc, .brave, .safari]

    /// Launch Services' app for a bundle id.
    public var appURL: @Sendable (String) -> URL?
    /// The installed app for a known application name.
    public var appURLByName: @Sendable (String) -> URL?

    public init(
        appURL: @escaping @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        appURLByName: @escaping @Sendable (String) -> URL? = { ImportEnvironment.applicationNamed($0) }
    ) {
        self.appURL = appURL
        self.appURLByName = appURLByName
    }

    /// The installed browsers and their apps, in offer order (any thread).
    public func locate() -> [(browser: ImportBrowser, app: URL)] {
        // Browsers, and apps that keep a browser profile (Claude, the ChatGPT app); WebKit
        // apps import their cookies from WebKit's store (Orion, ChatGPT Classic).
        let candidates = ImportBrowser.offered.filter { browser in
            [.browser, .appWithEmbeddedBrowser].contains(browser.kind) && !browser.refusesSessionData
                && [.chromium, .firefox, .safari, .webkit].contains(browser.family)
        }
        let rank = { (browser: ImportBrowser) in Self.leading.firstIndex(of: browser) ?? Self.leading.count }
        return candidates.sorted { rank($0) < rank($1) }.compactMap { browser in
            let app = browser.bundleIDs.compactMap(appURL).first
                ?? browser.appNames.compactMap(appURLByName).first
            return app.map { (browser: browser, app: $0) }
        }
    }
}

/// A browser on this Mac that cmux can import from, with its app icon
/// (``InstalledImportBrowsers`` finds them).
public struct InstalledImportBrowser {
    public let browser: ImportBrowser
    public let icon: NSImage

    public init(browser: ImportBrowser, icon: NSImage) {
        self.browser = browser
        self.icon = icon
    }
}

/// Finds the installed browsers once per launch, off the main thread, for the Import Cookies banner.
@MainActor
public final class InstalledImportBrowserFinder {
    /// Browsers cmux can import from, most used first; nil until found.
    public private(set) var browsers: [InstalledImportBrowser]?
    private var finding: Task<Void, Never>?
    private var waiting: [@MainActor ([InstalledImportBrowser]) -> Void] = []
    /// Finds the installed browsers' apps (any thread); tests pass their own.
    private let locate: @Sendable () -> [(browser: ImportBrowser, app: URL)]

    public init(locate: @escaping @Sendable () -> [(browser: ImportBrowser, app: URL)] = { InstalledImportBrowsers().locate() }) {
        self.locate = locate
    }

    /// Calls `done` with the installed browsers: at once when they are known, else after the one
    /// Launch Services lookup.
    public func find(then done: (@MainActor ([InstalledImportBrowser]) -> Void)? = nil) {
        if let browsers { done?(browsers); return }
        if let done { waiting.append(done) }
        guard finding == nil else { return }
        // task-owner: one Launch Services lookup and icon load per launch; ends after it
        finding = Task { [weak self, locate] in
            let loaded = await Task.detached { () -> [(browser: ImportBrowser, app: URL, cgImage: CGImage?, size: CGSize)] in
                locate().map { entry in
                    let icon = NSWorkspace.shared.icon(forFile: entry.app.path)
                    var rect = NSRect(x: 0, y: 0, width: 64, height: 64)
                    let cgImage = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil)
                    return (entry.browser, entry.app, cgImage, icon.size)
                }
            }.value
            let found = loaded.map { entry in
                let icon = entry.cgImage.map { NSImage(cgImage: $0, size: entry.size) }
                    ?? NSWorkspace.shared.icon(forFile: entry.app.path)
                return InstalledImportBrowser(browser: entry.browser, icon: icon)
            }
            guard let self else { return }
            browsers = found
            finding = nil
            let callbacks = waiting
            waiting = []
            for callback in callbacks { callback(found) }
        }
    }
}
