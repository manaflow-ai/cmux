public import AppKit
import CmuxNextCompat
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
    /// The user's default app for `url`, queried directly from LaunchServices.
    func defaultApplication(for url: URL) -> URL?
    func displayName(of app: URL) -> String
    /// The app's icon as PNG, about 32 px.
    func iconPNG(of app: URL) -> Data?
    func open(_ url: URL, withApplicationAt app: URL)
    @discardableResult
    func openInForeground(_ url: URL, withApplicationAt app: URL) -> Bool
}

public extension AgentPaneBrowserApps {
    func defaultApplication(for url: URL) -> URL? {
        applications().first
    }

    @discardableResult
    func openInForeground(_ url: URL, withApplicationAt app: URL) -> Bool {
        open(url, withApplicationAt: app)
        return true
    }
}

@MainActor public final class AgentPaneWorkspaceBrowsers: AgentPaneBrowserApps {
    private nonisolated final class BrowserListCache: Sendable {
        private struct State {
            var apps: [URL]?
            var refreshedAt: ContinuousClock.Instant?
            var refreshing = false
        }

        private let state = Mutex<State>(State())
        private let ttl: Duration
        private let now: @Sendable () -> ContinuousClock.Instant
        private let compute: @Sendable () -> [URL]

        init(
            ttl: Duration = LaunchServicesBundleURLCache.defaultTTL,
            now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            compute: @escaping @Sendable () -> [URL]
        ) {
            self.ttl = ttl
            self.now = now
            self.compute = compute
        }

        func applications() -> [URL] {
            enum Decision {
                case fresh([URL])
                case stale([URL], shouldRefresh: Bool)
                case missing
            }

            let current = now()
            let decision = state.withLock { entry -> Decision in
                guard let apps = entry.apps, let refreshedAt = entry.refreshedAt else { return .missing }
                if refreshedAt.duration(to: current) < ttl {
                    return .fresh(apps)
                }
                let shouldRefresh = !entry.refreshing
                if shouldRefresh {
                    entry.refreshing = true
                }
                return .stale(apps, shouldRefresh: shouldRefresh)
            }

            switch decision {
            case let .fresh(apps):
                return apps
            case let .stale(apps, shouldRefresh):
                if shouldRefresh {
                    // task-owner: one LaunchServices refresh for the https browser list; updates cache and exits
                    Task.detached(priority: .utility) { [self] in
                        let fresh = compute()
                        let stamp = now()
                        state.withLock { entry in
                            entry.apps = fresh
                            entry.refreshedAt = stamp
                            entry.refreshing = false
                        }
                    }
                }
                return apps
            case .missing:
                let resolved = compute()
                let stamp = now()
                state.withLock { entry in
                    entry.apps = resolved
                    entry.refreshedAt = stamp
                    entry.refreshing = false
                }
                return resolved
            }
        }
    }

    private let workspace: NSWorkspace
    private let listCache: BrowserListCache?
    private let displayNameLookup: @MainActor (URL) -> String

    public init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
        self.listCache = workspace === NSWorkspace.shared ? BrowserListCache(compute: Self.sharedApplications) : nil
        self.displayNameLookup = { app in
            FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        }
    }

    init(
        ttl: Duration = LaunchServicesBundleURLCache.defaultTTL,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        computeApps: @escaping @Sendable () -> [URL],
        displayNameLookup: @escaping @MainActor (URL) -> String = { app in
            FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        },
        workspace: NSWorkspace = .shared
    ) {
        self.workspace = workspace
        self.listCache = BrowserListCache(ttl: ttl, now: now, compute: computeApps)
        self.displayNameLookup = displayNameLookup
    }

    private nonisolated static func sharedApplications() -> [URL] {
        guard let probe = URL(string: "https://example.com/") else { return [] }
        let shared = NSWorkspace.shared
        var apps = shared.urlsForApplications(toOpen: probe)
        if let preferred = shared.urlForApplication(toOpen: probe), let index = apps.firstIndex(of: preferred) {
            apps.insert(apps.remove(at: index), at: 0)
        }
        return apps
    }

    public func applications() -> [URL] {
        if let listCache { return listCache.applications() }
        guard let probe = URL(string: "https://example.com/") else { return [] }
        var apps = workspace.urlsForApplications(toOpen: probe)
        if let preferred = workspace.urlForApplication(toOpen: probe), let index = apps.firstIndex(of: preferred) {
            apps.insert(apps.remove(at: index), at: 0)
        }
        return apps
    }

    public func defaultApplication(for url: URL) -> URL? {
        workspace.urlForApplication(toOpen: url)
    }

    public func displayName(of app: URL) -> String {
        if let cached = displayNames[app.path] { return cached }
        let name = displayNameLookup(app)
        if displayNames.count >= Self.maxIcons { displayNames.removeAll(keepingCapacity: true) }
        displayNames[app.path] = name
        return name
    }

    /// Each app's icon PNG and display name, by path. The "Open in" menu asked for up to 16 icons
    /// and display names on every open, each a draw/PNG encode or filesystem display-name read on
    /// the main actor. No stat to notice an app update: an updated browser refreshes when reopened.
    private static let maxIcons = 64
    private var displayNames: [String: String] = [:]
    private var icons: [String: Data?] = [:]

    public func iconPNG(of app: URL) -> Data? {
        if let cached = icons[app.path] { return cached }
        let png = Self.render(workspace.icon(forFile: app.path))
        if icons.count >= Self.maxIcons { icons.removeAll(keepingCapacity: true) }
        icons[app.path] = png
        return png
    }

    private static func render(_ icon: NSImage) -> Data? {
        let side = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    public func open(_ url: URL, withApplicationAt app: URL) {
        workspace.openInBackground([url], withApplicationAt: app)
    }

    @discardableResult
    public func openInForeground(_ url: URL, withApplicationAt app: URL) -> Bool {
        if let bundleID = Bundle(url: app)?.bundleIdentifier {
            NSApp?.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return workspace.openInBackground([url], withApplicationAt: app, configuration: configuration)
    }
}

/// The browsers the page was last shown, by opaque id. A new list replaces the ids, so an old or
/// made-up id opens nothing.
@MainActor final class AgentPaneBrowserChoices {
    private static let maxIconDataURLs = 64
    private(set) var apps: [String: URL] = [:]
    private var iconDataURLs: [String: (png: Data, url: String)] = [:]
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
            if let png = source.iconPNG(of: standard) {
                if let cached = iconDataURLs[standard.path], cached.png == png {
                    entry["icon"] = cached.url
                } else {
                    let url = "data:image/png;base64," + png.base64EncodedString()
                    if iconDataURLs.count >= Self.maxIconDataURLs { iconDataURLs.removeAll(keepingCapacity: true) }
                    iconDataURLs[standard.path] = (png, url)
                    entry["icon"] = url
                }
            }
            entries.append(entry)
        }
        return entries
    }

    func app(_ id: String) -> URL? { apps[id] }

    /// `browser.list`'s answer: the entries, and this app's own icon for the menu's first item.
    func reply(from source: any AgentPaneBrowserApps) -> [String: Any] {
        var reply: [String: Any] = ["browsers": list(from: source)]
        if let icon = ownIcon(from: source) { reply["cmuxIcon"] = icon }
        return reply
    }

    /// This app's own icon as a `data:` URL, for the menu's first item (cmux's browser pane): the
    /// running build's icon, so NIGHTLY shows NIGHTLY's. The source caches it like every other icon.
    func ownIcon(from source: any AgentPaneBrowserApps) -> String? {
        guard let own = ownBundle?.standardizedFileURL, let png = source.iconPNG(of: own) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }
}
