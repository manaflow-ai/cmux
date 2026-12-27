public import AppKit; public import CmuxNextWakeups
public import CmuxNextBrowserCore
public import Foundation

/// Favicon loader seam for ``TabFaviconStore`` so `CmuxNextFavicons` depends on `CmuxNextBrowserCore`, not `CmuxNextBrowser`.
public protocol TabFaviconLoading: Sendable {
    @MainActor func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage?
    func favicon(at url: URL, profile: BrowserProfileID) async -> NSImage?
}

public extension TabFaviconLoading {
    @MainActor func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage? { nil }
}

/// Closure-backed ``TabFaviconLoading`` adapter wired at the composition root.
public struct TabFaviconClosureLoader: TabFaviconLoading {
    private let cached: @MainActor @Sendable (URL, BrowserProfileID) -> NSImage?
    private let fetch: @Sendable (URL, BrowserProfileID) async -> NSImage?

    public init(cached: @escaping @MainActor @Sendable (URL, BrowserProfileID) -> NSImage?,
                fetch: @escaping @Sendable (URL, BrowserProfileID) async -> NSImage?) {
        self.cached = cached
        self.fetch = fetch
    }

    @MainActor public func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage? {
        cached(url, profile)
    }

    public func favicon(at url: URL, profile: BrowserProfileID) async -> NSImage? {
        await fetch(url, profile)
    }
}

/// Live-tab hooks read by ``TabFaviconStore`` without retaining or importing `BrowserTab`.
@MainActor
public struct TabFaviconLiveTab {
    public let readFavicon: @MainActor () -> NSImage?
    public let keepsOrigin: @MainActor () -> Bool
    public let fetch: @MainActor (URL) async -> NSImage??

    public init(readFavicon: @escaping @MainActor () -> NSImage?,
                keepsOrigin: @escaping @MainActor () -> Bool,
                fetch: @escaping @MainActor (URL) async -> NSImage??) {
        self.readFavicon = readFavicon
        self.keepsOrigin = keepsOrigin
        self.fetch = fetch
    }
}
