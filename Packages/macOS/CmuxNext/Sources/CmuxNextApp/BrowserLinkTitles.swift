import Foundation
import Observation

/// The text of the link a page's background tab came from (a Command-click), shown as that tab's title until its
/// page names itself. Chrome shows the bare address meanwhile (Lawrence 2026-12-02: "we need to fix and even improve
/// on top of how chrome does it"). By the link's address; an entry lives a minute and at most `limit` are kept.
@MainActor @Observable
final class BrowserLinkTitles {
    static let lifetime: Duration = .seconds(60)
    static let limit = 32
    private var titles: [String: (text: String, at: ContinuousClock.Instant)] = [:]
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    /// Link `text` (collapsed, at most 120 characters) titles a tab of `url` while that tab loads.
    func note(_ text: String, for url: URL) {
        guard let shown = Self.shown(text) else { return }
        let now = now()
        titles = titles.filter { now - $0.value.at < Self.lifetime }
        if titles.count >= Self.limit, let oldest = titles.min(by: { $0.value.at < $1.value.at })?.key { titles[oldest] = nil }
        titles[url.absoluteString] = (shown, now)
    }

    /// The link text for a tab of `url` whose strip title `title` is still a stand-in for one (its address, its
    /// host, or `untitled`), else nil.
    func title(for url: String?, showing title: String, untitled: String) -> String? {
        guard let url, let entry = titles[url], now() - entry.at < Self.lifetime,
              title == untitled || BrowserAddressTitle.isAddress(title, of: url) else { return nil }
        return entry.text
    }

    static func shown(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 120 ? String(words.prefix(119)) + "…" : words
    }
}

/// A browser tab's title that only stands in for its page's own: what Chromium titles a page that has none (its
/// address without the scheme), its address, its host, or a blank page's address.
enum BrowserAddressTitle {
    static func isAddress(_ title: String, of url: String?) -> Bool {
        let lowered = title.lowercased()
        if ["about:blank", "chrome://newtab/", "chrome://newtab"].contains(lowered) { return true }
        guard let url, !title.isEmpty else { return false }
        if title == url { return true }
        let bare = url.replacingOccurrences(of: "^[A-Za-z][A-Za-z0-9+.-]*://", with: "", options: .regularExpression)
        if title == bare || title + "/" == bare || bare + "/" == title { return true }
        return URL(string: url)?.host().map { $0 == title } ?? false
    }
}
