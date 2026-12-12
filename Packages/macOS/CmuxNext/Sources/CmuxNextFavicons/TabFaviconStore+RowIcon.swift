public import AppKit
public import CmuxNextBrowser
import CmuxNextTabs

extension TabFaviconStore {
    /// The icon of an omnibar suggestion row's site (Leo 2026-12-12: "we need to probably be having more favicons in
    /// our browser search results"). First the one already known for the site at `origin`: the favicon cache's icon
    /// at `address` (an open tab's or the site's `/favicon.ico`) or the origin's last good icon, kept on disk across
    /// launches (``OriginFaviconKeeper``). A miss with `fetching` on asks `fetch` (the row's tab fetches it as it
    /// fetches icons) and keeps what lands for the origin, so the next keystroke's row is a memory read. A site whose
    /// `/favicon.ico` is refused (chatgpt.com) drew the row's clock although its icon was on disk.
    /// - Parameters:
    ///   - persist: off for an incognito tab (nothing written to disk).
    ///   - fetching: off answers only a known icon and never touches the network (the typed address, maybe half typed).
    public func rowIcon(at address: String, origin: String, profile: BrowserProfileID, persist: Bool, fetching: Bool,
                        fetch: (URL) async -> NSImage?) async -> NSImage? {
        let known = { [weak self] () -> NSImage? in
            self?.face(for: address, profile: profile, origin: origin, persist: persist, fetching: false)
                .map { NSImage(cgImage: $0.cgImage, size: .zero) }
        }
        if let image = known() { return image }
        guard fetching, let url = URL(string: address) else { return nil }
        guard let image = await fetch(url) else {
            // The site's kept icon, asked of the disk by the first read, may have landed since.
            return known()
        }
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            kept.keep(TabImage(cgImage), origin: origin, profile: profile, persist: persist)
        }
        return image
    }
}
