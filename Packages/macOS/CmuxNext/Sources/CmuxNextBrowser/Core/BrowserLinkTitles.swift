public import Foundation
import Observation

/// The text of the link a page's background tab came from (a Command-click), shown as that tab's title while its
/// page loads and has not named itself. Chrome shows the bare address meanwhile (Lawrence 2026-12-02: "we need to fix
/// and even improve on top of how chrome does it"). By the link's address (``key(_:)``); an entry lives a minute and
/// at most `limit` are kept. In the browser target, not the App (code-quality.md SW14).
@MainActor @Observable
public final class BrowserLinkTitles {
    static let lifetime: Duration = .seconds(60)
    static let limit = 32
    private var titles: [String: (text: String, at: ContinuousClock.Instant)] = [:]
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    public init() {}

    /// A background tab `page` opens (`intent`, a Command-click's): its link's text, read from `page` now, while the
    /// link is there. Only for a web address.
    public func noteLink(of intent: BrowserTabIntent, from page: any BrowserTab) {
        let url: URL?
        switch intent {
        case .openURL(let target, .backgroundTab): url = target
        case .adoptTab(let child, .backgroundTab): url = child.state.url
        default: url = nil
        }
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        Task { @MainActor [weak self] in
            let text = await page.linkText(for: url)
            self?.note(text, for: url)
        }
    }

    /// Link `text` (collapsed, at most 120 characters) titles a tab of `url` while that tab loads.
    func note(_ text: String, for url: URL) {
        guard let shown = Self.shown(text) else { return }
        let now = now(), key = Self.key(url.absoluteString)
        if titles.contains(where: { now - $0.value.at >= Self.lifetime }) { titles = titles.filter { now - $0.value.at < Self.lifetime } }
        if titles[key] == nil, titles.count >= Self.limit, let oldest = titles.min(by: { $0.value.at < $1.value.at })?.key {
            titles[oldest] = nil
        }
        titles[key] = (shown, now)
    }

    /// The link text for a loading tab of `url` whose strip title `title` is still a stand-in for one (its address,
    /// its host, or `untitled`), else nil. The caller reads the page's load state, so the title goes with the load.
    public func title(for url: String?, showing title: String, untitled: String) -> String? {
        guard let url, let entry = titles[Self.key(url)], now() - entry.at < Self.lifetime,
              title == untitled || BrowserAddressTitle.isAddress(title, of: url) else { return nil }
        return entry.text
    }

    /// One key for an address an engine writes with or without the root path's slash (`https://a.com`,
    /// `https://a.com/`).
    static func key(_ url: String) -> String {
        guard var parts = URLComponents(string: url), parts.path.isEmpty, parts.host != nil else { return url }
        parts.path = "/"
        return parts.string ?? url
    }

    static func shown(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 120 ? String(words.prefix(119)) + "…" : words
    }
}

/// A browser tab's title that only stands in for its page's own: what Chromium titles a page that has none (its
/// address without the scheme), its address, its host, or a blank page's address.
nonisolated enum BrowserAddressTitle {
    private static let urlSchemeRegex = try? NSRegularExpression(pattern: "^[A-Za-z][A-Za-z0-9+.-]*://")

    static func isAddress(_ title: String, of url: String?) -> Bool {
        let lowered = title.lowercased()
        if ["about:blank", "chrome://newtab/", "chrome://newtab"].contains(lowered) { return true }
        guard let url, !title.isEmpty else { return false }
        if title == url { return true }
        let bare = urlSchemeRegex?.stringByReplacingMatches(in: url, range: NSRange(url.startIndex..., in: url), withTemplate: "") ?? url
        if title == bare || title + "/" == bare || bare + "/" == title { return true }
        return URL(string: url)?.host().map { $0 == title } ?? false
    }
}
