import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextTabs
import CoreGraphics

/// Hover-card thumbnails: a live snapshot while the tab has a surface, else
/// the last preview kept in the 32 MB LRU. The New Tab and blank pages
/// picture nothing (a flat page in the theme background), and neither does a
/// flat capture (a page that had not painted, a terminal with only its prompt):
/// the card shows no thumbnail. A page tab's (Markdown, a diff, Settings) comes from ``PageTabPictures``; a chat's from ``AgentPanePictures``.
final class TabPreviewSource: TabPreviewProvider {
    private unowned let cache: TabContentCache
    private let pages: InternalPageTabStore  // AppServices owns both; the store holds nothing of this
    let chats: AgentPanePictures
    let pictures = PanePictures()  // a terminal's and a page's, taken again only after a change

    init(cache: TabContentCache, pages: InternalPageTabStore, images: AgentPaneLaunchImages, chats: @escaping @MainActor (String) -> AgentPaneView?) {
        (self.cache, self.pages) = (cache, pages)
<<<<<<< Updated upstream
        self.chats = AgentPanePictures(view: chats, images: images, keep: { [previews = cache.previews] in previews.insert($1, for: $0) }, persist: { [weak cache] in cache?.keepCardPicture($1, for: $0) })
=======
        self.chats = AgentPanePictures(view: chats, images: images, keep: { [previews = cache.previews] in previews.insert($1, for: $0) })
>>>>>>> Stashed changes
    }

    func previewImage(for tab: TabID, maxPixelSize: CGSize) async -> CGImage? { await previewImage(for: tab, maxPixelSize: maxPixelSize, prompts: false) }
    /// `prompts`: a shell showing only its prompt is pictured too (the sidebar workspace card's tiles, #56159).
    func previewImage(for tab: TabID, maxPixelSize: CGSize, prompts: Bool) async -> CGImage? {
        if let page = pages.existingView(tab.rawValue) { return await pages.pictures.picture(of: page, maxPixelSize: maxPixelSize) }
        let image = await chats.picture(tab.rawValue, fit: maxPixelSize) { [key = tab.rawValue] in
            await pictures.picture(key, terminalChanges: cache.terminals[key]?.session.frameChanges.generation, pageVersion: cache.browsers[key]?.tab.state.pictureVersion,
<<<<<<< Updated upstream
                                   maxPixelSize: maxPixelSize) { await cache.previewImage(for: key, maxPixelSize: maxPixelSize, prompts: prompts) }
=======
                                   maxPixelSize: maxPixelSize) { await cache.previewImage(for: key, maxPixelSize: maxPixelSize) }
>>>>>>> Stashed changes
        }
        return await Self.shown(image, key: tab.rawValue, cache: cache)
    }

    /// What a tab or screen card or a drag ghost pictures of `key`'s `image`: nothing on the
    /// New Tab page, and nothing for a flat capture, a page's or a terminal's (a shell showing
    /// only its prompt over a see-through background pictured as an empty gray well, Leo
    /// 2026-10-20).
    static func shown(_ image: CGImage?, key: String, cache: TabContentCache) async -> CGImage? {
        if let page = cache.browsers[key]?.tab, BrowserNewTabPage.isNewTabPage(page.state.url) { return nil }
        guard let image else { return nil }
        return await ThumbnailStats.measure(image)?.isBlank == true ? nil : image
    }
}
