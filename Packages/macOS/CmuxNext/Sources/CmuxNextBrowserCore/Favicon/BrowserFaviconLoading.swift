public import AppKit
public import Foundation

/// Loads favicons for tabs.
public protocol BrowserFaviconLoading: AnyObject {
    /// The favicon at `url` for a page of `profile`, or nil.
    func favicon(at url: URL, profile: BrowserProfileID) async -> NSImage?
    /// The icon at `url` for `profile` when it is already loaded (by any fetch, a tab's own included); never fetches.
    func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage?
}

extension BrowserFaviconLoading {
    /// A loader without a cache has none loaded.
    public func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage? { nil }
}

/// The live-tab surface ``TabFaviconStore`` and ``OriginFaviconKeeper`` read to adopt, keep, and
/// fetch favicons without depending on ``CmuxNextBrowser``.
@MainActor
public protocol FaviconTabSource: AnyObject, Sendable {
    var favicon: NSImage? { get }
    /// Whether the tab's address and icon belong to one committed document.
    var keepsOriginFavicon: Bool { get }
    func fetchFavicon(_ url: URL) async -> NSImage?
}
