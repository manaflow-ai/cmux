public import Foundation

extension BrowserTab {
    /// The visible text of this page's first main-frame link to `url`: the context menu's Copy Link Text, and a
    /// Command-clicked link's text as its background tab's title while that tab loads. Empty when no link in the
    /// main frame matches or the page does not answer. One script in the page world: a page can only misreport its
    /// own text.
    public func linkText(for url: URL) async -> String {
        guard let quoted = (try? JSONEncoder().encode(url.absoluteString)).flatMap({ String(data: $0, encoding: .utf8) }) else { return "" }
        let script = """
        (() => { const u = \(quoted); for (const a of document.links) { if (a.href === u) \
        return (a.innerText || a.textContent || '').trim().slice(0, 4096); } return ''; })()
        """
        guard case .string(let text)? = try? await evaluate(script, world: .page, gesture: .cmux) else { return "" }
        return text
    }
}
