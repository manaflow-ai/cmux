import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextTabs
import CoreGraphics

/// Hover-card thumbnails of every tab kind: its live picture when its content gives one (a terminal's frame,
/// a page, a page tab's ``PageTabPictures``, an agent chat's page), else its last known one on disk
/// (``TabPictureKeeper``); a tab with none gets the compact card (``hasPreview(for:)``). The New Tab and
/// blank pages and a flat capture picture nothing.
final class TabPreviewSource: TabPreviewProvider {
    private unowned let cache: TabContentCache
    private let pages: InternalPageTabStore  // AppServices owns both; the store holds nothing of this
    let keeper: TabPictureKeeper
    var snapshots: TabSnapshotStore { keeper.snapshots }
    /// The agent chat view of a tab key, when one is built (AppServices: the agent tab store's).
    var agentView: (String) -> AgentPaneView? = { _ in nil }

    init(cache: TabContentCache, pages: InternalPageTabStore, snapshots: TabSnapshotStore = TabSnapshotStore(directory: nil)) {
        (self.cache, self.pages, keeper) = (cache, pages, TabPictureKeeper(snapshots: snapshots))
        keeper.isOffTheRecord = { [weak cache] key in cache?.isOffTheRecord(key) ?? true }
        cache.onPagePicture = { [weak keeper] key, image in keeper?.keep(image, for: key) }  // its leave and hibernation pictures
    }

    func previewImage(for tab: TabID, maxPixelSize: CGSize) async -> CGImage? {
        if isNewTabPage(tab.rawValue) { return nil }
        return await keeper.picture(tab.rawValue, maxPixelSize: maxPixelSize, live: await liveImage(tab.rawValue, maxPixelSize: maxPixelSize))
    }

    func hasPreview(for tab: TabID) -> Bool {
        let key = tab.rawValue
        return !isNewTabPage(key) && (snapshots.has(key) || cache.hasKeptPreview(key) || pages.pictures.cache.image(for: key) != nil)
    }

    /// `key` stops being the tab its pane shows (a switch, before it hides, hibernates or unloads). A browser
    /// page's own leave capture keeps its picture; a terminal renders its frame off the main thread; an agent
    /// chat or a page tab is pictured hidden a moment later.
    func tabWillLeave(_ key: String) {
        if isNewTabPage(key) { return }
        if let session = cache.terminals[key]?.session {
            guard session.showsOutput || session.showsHeldFrame else { return }  // a new shell's prompt: nothing to picture
            keeper.leave(key, delayed: false) { await session.shownFrameInBackground(maxPixelSize: TabSnapshotStore.pixelSize.width) }
        } else if pages.existingView(key) != nil || agentView(key) != nil {
            keeper.leave(key, delayed: true) { [weak self] in await self?.contentPicture(key, maxPixelSize: TabSnapshotStore.pixelSize) }
        }
    }

    private func liveImage(_ key: String, maxPixelSize: CGSize) async -> CGImage? {
        guard pages.existingView(key) != nil || agentView(key) != nil else {
            return await Self.shown(cache.previewImage(for: key, maxPixelSize: maxPixelSize), key: key, cache: cache)
        }
        // A hidden agent chat with a kept picture shows that one (taken when it was left): no page capture on a hover.
        if let view = agentView(key), view.window == nil || view.isHiddenOrHasHiddenAncestor, snapshots.has(key) { return nil }
        return await Self.shown(contentPicture(key, maxPixelSize: maxPixelSize), key: key, cache: cache)
    }

    private func contentPicture(_ key: String, maxPixelSize: CGSize) async -> CGImage? {
        if let page = pages.existingView(key) { return await pages.pictures.picture(of: page, maxPixelSize: maxPixelSize) }
        guard let view = agentView(key), let image = await view.pageImage(),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return await PreviewImageCache.fit(cg, maxPixelSize)
    }

    private func isNewTabPage(_ key: String) -> Bool {
        cache.browsers[key].map { BrowserNewTabPage.isNewTabPage($0.tab.state.url) } ?? false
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
