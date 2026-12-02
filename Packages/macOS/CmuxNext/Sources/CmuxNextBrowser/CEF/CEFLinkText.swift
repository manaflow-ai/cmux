import Foundation

/// The text of a link Chromium's context menu names by address only (``BrowserLinkText``).
enum CEFLinkText {
    static func text(for url: URL, in tab: CEFTab) async -> String {
        await BrowserLinkText.text(for: url, in: tab)
    }
}
