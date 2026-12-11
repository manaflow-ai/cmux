import Foundation

/// The text of a link Chromium's context menu names by address only (``BrowserTab/linkText(for:)``).
enum CEFLinkText {
    static func text(for url: URL, in tab: CEFTab) async -> String {
        await tab.linkText(for: url)
    }
}
