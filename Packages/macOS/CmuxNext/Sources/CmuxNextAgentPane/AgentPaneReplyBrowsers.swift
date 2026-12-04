public import AppKit
import CmuxNextCompat
import CmuxNextWakeups
public import Foundation

/// The installed web browsers for a preview card's "Open in" menu (decision D6). The page gets
/// only an opaque id, a name and an icon for each; it sends back `{url, browserId}`, and the host
/// opens only an app from the list it made, only for a validated http(s) URL
/// (``AgentPaneReplyRequest/webURL(_:)``), with `NSWorkspace.openInBackground(_:withApplicationAt:)`: no
/// shell, no `open(1)`, never an app path or name from the page (unlike
/// `LinkMenu.application(named:)`, which takes any name).
@MainActor public protocol AgentPaneBrowserApps: AnyObject {
    /// The apps that open `https` URLs, the default first.
    func applications() -> [URL]
    func displayName(of app: URL) -> String
    /// The app's icon as PNG, about 32 px.
    func iconPNG(of app: URL) -> Data?
    func open(_ url: URL, withApplicationAt app: URL)
}

@MainActor public final class AgentPaneWorkspaceBrowsers: AgentPaneBrowserApps {
    private let workspace: NSWorkspace

    public init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    public func applications() -> [URL] {
        guard let probe = URL(string: "https://example.com/") else { return [] }
        var apps = workspace.urlsForApplications(toOpen: probe)
        if let preferred = workspace.urlForApplication(toOpen: probe), let index = apps.firstIndex(of: preferred) {
            apps.insert(apps.remove(at: index), at: 0)
        }
        return apps
    }

    public func displayName(of app: URL) -> String {
        FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    /// Each app's icon PNG, by path. The "Open in" menu asked for up to 16 icons on every open,
    /// each a draw and a PNG encode on the main actor. No stat to notice an app update (that is
    /// disk I/O on the main actor): an updated browser shows its old icon until the pane reopens.
    private var icons: [String: Data?] = [:]

    public func iconPNG(of app: URL) -> Data? {
        if let cached = icons[app.path] { return cached }
        let png = Self.render(workspace.icon(forFile: app.path))
        icons[app.path] = png
        return png
    }

    var usesSharedWorkspace: Bool { workspace === NSWorkspace.shared }

    func cachedIconsSnapshot() -> [String: Data?] { icons }

    func mergeCachedIcons(_ rendered: [String: Data?]) {
        for (path, png) in rendered where icons[path] == nil { icons[path] = png }
    }

    nonisolated struct ListedBrowser: Sendable {
        let id: String
        let url: URL
        let name: String
        let icon: String?
    }

    nonisolated struct ListedBrowsers: Sendable {
        let browsers: [ListedBrowser]
        let renderedIcons: [String: Data?]
    }

    /// Queries LaunchServices, reads bundle identifiers, and renders uncached 32 px browser icons off
    /// the main actor (same bitmap drawing pattern as `ImportAppIconCache.renderLive`).
    nonisolated static func listSync(ownBundle: URL?, cachedIcons: [String: Data?]) -> ListedBrowsers {
        guard let probe = URL(string: "https://example.com/") else { return ListedBrowsers(browsers: [], renderedIcons: [:]) }
        let workspace = NSWorkspace.shared
        var apps = workspace.urlsForApplications(toOpen: probe)
        if let preferred = workspace.urlForApplication(toOpen: probe), let index = apps.firstIndex(of: preferred) {
            apps.insert(apps.remove(at: index), at: 0)
        }
        let ownStandard = ownBundle?.standardizedFileURL
        var seen = Set<String>()
        var entries: [ListedBrowser] = []
        var rendered: [String: Data?] = [:]
        for app in apps.prefix(16) {
            let standard = app.standardizedFileURL
            guard standard != ownStandard else { continue }
            let bundleID = Bundle(url: standard)?.bundleIdentifier ?? standard.path
            guard seen.insert(bundleID).inserted else { continue }
            let id = UUID().uuidString
            let name = FileManager.default.displayName(atPath: standard.path).replacingOccurrences(of: ".app", with: "")
            let png: Data?
            if let cached = cachedIcons[standard.path] {
                png = cached
            } else {
                let made = render(workspace.icon(forFile: standard.path))
                rendered[standard.path] = made
                png = made
            }
            let icon = png.map { "data:image/png;base64," + $0.base64EncodedString() }
            entries.append(ListedBrowser(id: id, url: standard, name: name, icon: icon))
        }
        return ListedBrowsers(browsers: entries, renderedIcons: rendered)
    }

    @concurrent nonisolated static func listOffMain(ownBundle: URL?, cachedIcons: [String: Data?],
                                                  work: BackgroundWork?) async -> ListedBrowsers {
        if let work, let listed = try? await work.run(.userVisible, mayBlock: .system, {
            listSync(ownBundle: ownBundle, cachedIcons: cachedIcons)
        }) {
            return listed
        }
        return listSync(ownBundle: ownBundle, cachedIcons: cachedIcons)
    }

    private nonisolated static func render(_ icon: NSImage) -> Data? {
        let side = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        context.flushGraphics()
        return rep.representation(using: .png, properties: [:])
    }

    public func open(_ url: URL, withApplicationAt app: URL) {
        workspace.openInBackground([url], withApplicationAt: app)
    }
}

/// The browsers the page was last shown, by opaque id. A new list replaces the ids, so an old or
/// made-up id opens nothing.
@MainActor final class AgentPaneBrowserChoices {
    private(set) var apps: [String: URL] = [:]
    /// This app, which is never offered (its own browser pane is the menu's first item).
    var ownBundle: URL? = Bundle.main.bundleURL

    /// The menu's entries; the ids stay valid until the next list.
    func list(from source: any AgentPaneBrowserApps) -> [[String: String]] {
        apps = [:]
        var entries: [[String: String]] = []
        var seen = Set<String>()
        for app in source.applications().prefix(16) {
            let standard = app.standardizedFileURL
            guard standard != ownBundle?.standardizedFileURL else { continue }
            let bundleID = Bundle(url: standard)?.bundleIdentifier ?? standard.path
            guard seen.insert(bundleID).inserted else { continue }
            let id = UUID().uuidString
            apps[id] = standard
            var entry = ["id": id, "name": source.displayName(of: standard)]
            if let png = source.iconPNG(of: standard) { entry["icon"] = "data:image/png;base64," + png.base64EncodedString() }
            entries.append(entry)
        }
        return entries
    }

    /// Async menu entries for `async` callers: runs LaunchServices, `Bundle(url:)` reads, and icon
    /// PNG/base64 encoding off the main actor when using the default `NSWorkspace.shared` source.
    func listAsync(from source: any AgentPaneBrowserApps, work: BackgroundWork? = nil) async -> [[String: String]] {
        guard let workspaceBrowsers = source as? AgentPaneWorkspaceBrowsers,
              workspaceBrowsers.usesSharedWorkspace else {
            return list(from: source)
        }
        let listed = await AgentPaneWorkspaceBrowsers.listOffMain(
            ownBundle: ownBundle,
            cachedIcons: workspaceBrowsers.cachedIconsSnapshot(),
            work: work
        )
        workspaceBrowsers.mergeCachedIcons(listed.renderedIcons)
        apps = [:]
        var entries: [[String: String]] = []
        entries.reserveCapacity(listed.browsers.count)
        for browser in listed.browsers {
            apps[browser.id] = browser.url
            var entry = ["id": browser.id, "name": browser.name]
            if let icon = browser.icon { entry["icon"] = icon }
            entries.append(entry)
        }
        return entries
    }

    func app(_ id: String) -> URL? { apps[id] }
}
