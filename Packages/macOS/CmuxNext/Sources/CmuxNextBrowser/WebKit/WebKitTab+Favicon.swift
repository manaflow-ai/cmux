public import AppKit
public import Foundation

/// A WebKit page's own favicon, fetched by the page as a Chromium tab's is through its own request context
/// (cx-d0d.8). The app's cookieless fetch (``BrowserFaviconLoader``) goes through the egress gate, which refuses a
/// site's own host in dev and nightly builds, so a WebKit tab on a site no Chromium tab had fetched kept the globe:
/// a Spotify tab moved to WebKit as it arrived (T5 review), or one that opened there by its site rule.
extension WebKitTab {
    /// The favicon at `url` as this page fetches it: the icon its document names, or one on its own origin, through
    /// the page (its cookies, its network process, under its CORS rules); else the app's cookieless fetch.
    public func fetchFavicon(_ url: URL) async -> NSImage? {
        let loader = BrowserFaviconLoader.shared
        if let cached = loader.cachedFavicon(at: url, profile: profileID) { return cached }
        if WebKitPageFavicon.fetchesInPage(url, page: state.url, named: state.faviconURL), !isClosed, !webView.cmuxIsSuspended,
           let value = try? await callFunction(WebKitPageFavicon.fetchBody, arguments: ["url": .string(url.absoluteString),
                                                                                       "maxBytes": .number(Double(BrowserFaviconLoader.maximumBytes))],
                                               world: .isolated, gesture: .cmux),
           let data = value.stringValue.flatMap(WebKitPageFavicon.data(fromDataURL:)),
           let image = await loader.storeDecodedOffMain(data, at: url, profile: profileID) {
            return image
        }
        return await (engine?.faviconLoader ?? loader).favicon(at: url, profile: profileID)
    }
}

/// What a WebKit page fetches of its own favicon, and how its answer reads.
nonisolated enum WebKitPageFavicon {
    /// Whether the page fetches the icon at `icon` itself: the one its document names (`named`, the page's
    /// `faviconURL`), or any on the page's own origin. Another site's icon (an address bar row's) is not fetched by
    /// this page, which would tell that site the page's origin.
    static func fetchesInPage(_ icon: URL, page: URL?, named: URL?) -> Bool {
        guard let scheme = icon.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        if icon == named { return true }
        guard let page, let iconOrigin = OriginKey(icon), let pageOrigin = OriginKey(page) else { return false }
        return iconOrigin == pageOrigin
    }

    /// The bytes of a `data:` URL the fetch answers (`data:image/x-icon;base64,...`), nil for any other text.
    static func data(fromDataURL text: String) -> Data? {
        guard text.hasPrefix("data:"), let comma = text.firstIndex(of: ","), text[..<comma].hasSuffix(";base64") else { return nil }
        return Data(base64Encoded: String(text[text.index(after: comma)...]))
    }

    /// An async function of `url` and `maxBytes`: the icon as a `data:` URL, or null (a failed or refused fetch, an
    /// empty or oversized body, 10 s without an answer). Runs in the isolated world, so the page's own `fetch` and
    /// `FileReader` overrides do not see it.
    static let fetchBody = #"""
    try {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 10000);
      const response = await fetch(url, { credentials: 'same-origin', signal: controller.signal });
      const blob = response.ok ? await response.blob() : null;
      clearTimeout(timer);
      if (!blob || blob.size === 0 || blob.size > maxBytes) return null;
      return await new Promise((resolve) => {
        const reader = new FileReader();
        reader.onload = () => resolve(typeof reader.result === 'string' ? reader.result : null);
        reader.onerror = () => resolve(null);
        reader.readAsDataURL(blob);
      });
    } catch (error) {
      return null;
    }
    """#

    /// `scheme://host:port` with the scheme's default port filled in.
    private struct OriginKey: Equatable {
        let scheme: String, host: String, port: Int

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
            self.scheme = scheme
            self.host = host
            port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        }
    }
}
