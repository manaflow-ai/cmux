public import Foundation

/// The visible text of a page's link: the context menu's Copy Link Text, and a Command-clicked link's text as its
/// background tab's title while that tab loads.
public enum BrowserLinkText {
    /// The visible text of the main frame's first link to `url` in `page`; empty when no link in the main frame
    /// matches or the page does not answer. One script in the page world: a page can only misreport its own text.
    @MainActor public static func text(for url: URL, in page: any BrowserTab) async -> String {
        guard let quoted = (try? JSONEncoder().encode(url.absoluteString)).flatMap({ String(data: $0, encoding: .utf8) }) else { return "" }
        let script = """
        (() => { const u = \(quoted); for (const a of document.links) { if (a.href === u) \
        return (a.innerText || a.textContent || '').trim().slice(0, 4096); } return ''; })()
        """
        guard case .string(let text)? = try? await page.evaluate(script, world: .page, gesture: .cmux) else { return "" }
        return text
    }
}
