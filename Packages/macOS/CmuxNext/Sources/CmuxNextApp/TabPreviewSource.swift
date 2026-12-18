import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextTabs
import CoreGraphics

/// Hover-card thumbnails: a live snapshot while the tab has a surface, else
/// the last preview kept in the 32 MB LRU. The New Tab and blank pages
/// picture nothing (a flat page in the theme background), and neither does a
/// flat capture (a page that had not painted, a cleared terminal):
/// the card shows no thumbnail; a shell at its prompt is pictured. A page tab's (Markdown, a diff, Settings) comes from ``PageTabPictures``; a chat's from ``AgentPanePictures``.
final class TabPreviewSource: TabPreviewProvider {
    private unowned let cache: TabContentCache
    private let pages: InternalPageTabStore  // AppServices owns both; the store holds nothing of this
    let chats: AgentPanePictures
    let pictures = PanePictures()  // a terminal's and a page's, taken again only after a change

    init(cache: TabContentCache, pages: InternalPageTabStore, images: AgentPaneLaunchImages, chats: @escaping @MainActor (String) -> AgentPaneView?) {
        (self.cache, self.pages) = (cache, pages)
        self.chats = AgentPanePictures(view: chats, images: images, keep: { [previews = cache.previews] in previews.insert($1, for: $0) }, persist: { [weak cache] in cache?.keepCardPicture($1, for: $0) })
    }

    /// The tab strip's hover card (its only `TabPreviewProvider` caller): a shell at its prompt is pictured (an empty well read as a failed load, 2026-12-01).
    func previewImage(for tab: TabID, maxPixelSize: CGSize) async -> CGImage? { await previewImage(for: tab, maxPixelSize: maxPixelSize, prompts: true) }
    /// `prompts`: a shell showing only its prompt is pictured too (the tab card, the sidebar tiles #56159; Home links pass false).
    func previewImage(for tab: TabID, maxPixelSize: CGSize, prompts: Bool) async -> CGImage? {
        if let page = pages.existingView(tab.rawValue) { return await pages.pictures.picture(of: page, maxPixelSize: maxPixelSize) }
        let image = await chats.picture(tab.rawValue, fit: maxPixelSize) { [key = tab.rawValue] in
            await pictures.picture(key, terminalChanges: cache.terminals[key]?.session.frameChanges.generation, pageVersion: cache.browsers[key]?.tab.state.pictureVersion,
                                   maxPixelSize: maxPixelSize) { await cache.previewImage(for: key, maxPixelSize: maxPixelSize, prompts: prompts) }
        }
        return await Self.shown(image, key: tab.rawValue, cache: cache)
    }

    /// What a tab or screen card or a drag ghost pictures of `key`'s `image`: nothing on the New Tab page,
    /// and nothing for a flat capture, a page's or a terminal's (a cleared screen, nothing drawn: an empty gray
    /// well, Leo 2026-10-20). A shell at its prompt has its prompt's line, so it is kept where `prompts` asked for it.
    static func shown(_ image: CGImage?, key: String, cache: TabContentCache) async -> CGImage? {
        if let page = cache.browsers[key]?.tab, !BrowserNewTabPage.showsPreview(for: page.state.url, capturedURL: cache.pageThumbnailURLs[key]) { return nil }
        guard let image else { return nil }
        return await ThumbnailStats.measure(image)?.isBlank == true ? nil : image
    }
}
