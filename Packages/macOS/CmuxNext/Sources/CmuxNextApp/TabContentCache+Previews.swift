import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextTerminal
import CoreGraphics
import Foundation

/// Hover card and drag thumbnails of `TabContentCache` tabs.
extension TabContentCache {
    /// A tab's thumbnail. Terminals render one off the main thread. A page on screen is pictured on demand when its
    /// version moved since its last picture (once per navigation or load), or while it loads with none; a hidden one
    /// returns its last picture, in memory, else on disk (a tab not shown since the relaunch has no page, cmux#56141);
    /// nil: the card shows its placeholder. `captureIfMissing` (a tab drag) also asks for a hidden page that has none.
    func previewImage(for key: String, maxPixelSize: CGSize, captureIfMissing: Bool = false, prompts: Bool = false) async -> CGImage? {
        if let entry = terminals[key] {
            guard prompts || entry.session.showsOutput || entry.session.showsHeldFrame else { return nil }
            let owner = ObjectIdentifier(entry.session), gen = entry.session.frameChanges.generation
            if let cached = previews.stampedImage(for: key, owner: owner, generation: gen, covering: maxPixelSize) { return cached }
            if let image = await TerminalSnapshotRenderer.shownFrame(of: entry.session, targetPixelSize: maxPixelSize) { previews.insert(image, for: key, owner: owner, generation: gen, requestedSize: maxPixelSize); return image }
        } else if let image = await lastFrames.preview(key)?.snapshot(maxPixelSize: max(maxPixelSize.width, maxPixelSize.height)) ?? lastFrames.picture(key) {
            return image // an evicted (hibernated) terminal: its last frame, pictured on demand, else the picture taken at its eviction
        }
        let held = pageThumbnails.image(for: key)
        if let entry = browsers[key], !pagePictureIsCurrent(entry, key: key),  // one capture at a time
           (shownPages.contains(key) && (entry.tab.state.phase == .finished || held == nil)) || (captureIfMissing && held == nil),
           let image = await capturePage(entry, key: key, accepts: { [weak self] in self?.browsers[key] === entry }) {
            return await PreviewImageCache.coverFit(image, maxPixelSize)
        }
        // Leave, hibernation and disk pictures decode from their JPEG when drawn: the card gets a bitmap made off the main thread.
        var kept = held ?? previews.image(for: key) ?? hibernation?.snapshots.image(for: key)
        if kept == nil { kept = await pageFrames?.lastPicture(key) }; if kept == nil { kept = await cardPictures?.lastPicture(key) } // a terminal's or chat's from before the relaunch (#56159)
        guard let image = kept else { return nil }
        return await PreviewImageCache.decodedCover(image, maxPixelSize)
    }

    /// R131: the hover card thumbnail of a page that left the screen. The
    /// engine capture (WKWebView takeSnapshot, CEF Page.captureScreenshot)
    /// starts on the main thread, so it happens once here, on leave, and
    /// never on a hover; the image is scaled off the main thread and kept
    /// in `pageThumbnails` only while this hide is still the tab's latest
    /// transition and the tab still has this page. Asked in this turn, before the hide: Chromium pictures no hidden page (P0 #1).
    func capturePagePreview(_ entry: BrowserEntry, key: String, token: ContentLifecycle<String>.Token) {
        guard let request = beginPageCapture(entry, key: key) else { return }
        Task { [weak self] in
            _ = await self?.finishPageCapture(request, key: key) { [weak self] in
                guard let self, self.browsers[key] === entry, self.lifecycle.accepts(key, token) else {
                    self?.trace(key, "preview \(token) dropped (stale)")
                    return false
                }
                return true
            }
        }
    }

    func forgetPagePicture(_ key: String, kept: Bool = false) { pageThumbnails.remove(key); pageThumbnailVersions[key] = nil; pageThumbnailURLs[key] = nil; if kept { pageFrames?.remove(key) } } // kept: the tab stays (its page navigated past the picture), so its copy on disk (the next launch's card) goes too

    /// The page's picture is of its version now (`BrowserTabState.pictureVersion`) and still cached.
    func pagePictureIsCurrent(_ entry: BrowserEntry, key: String) -> Bool {
        pageThumbnails.image(for: key) != nil && pageThumbnailVersions[key] == entry.tab.state.pictureVersion
    }

    /// One engine capture of `entry` at a time (it starts on the main thread, under the capture deadline), kept with the
    /// version it was started at when `accepts`; a blank picture is kept without a version, so the next leave or hover tries again.
    private func capturePage(_ entry: BrowserEntry, key: String, accepts: @escaping () -> Bool) async -> CGImage? {
        guard let request = beginPageCapture(entry, key: key) else { return nil }
        return await finishPageCapture(request, key: key, accepts: accepts)
    }

    /// Asks the engine for `entry`'s picture in this turn, at most one per page at a time (`version`, `url`, `commits`: the page's then; no `url` while a navigation is provisional, whose address is not the pictured page's; `commits` only for a page pictured while shown, `onNewDocument`).
    private func beginPageCapture(_ entry: BrowserEntry, key: String) -> (request: BrowserPictureRequest, version: Int, url: String?, commits: Int?)? {
        guard pageCapturesInFlight.insert(key).inserted else { return nil }
        let state = entry.tab.state; return (entry.tab.beginThumbnail(), state.pictureVersion, state.isWaiting ? nil : state.url?.absoluteString, entry.tab.picturesAtHide ? nil : state.commits)
    }

    /// Awaits a capture ``beginPageCapture(_:key:)`` started, under the capture deadline, and keeps it when `accepts`.
    private func finishPageCapture(_ capture: (request: BrowserPictureRequest, version: Int, url: String?, commits: Int?), key: String, accepts: @escaping () -> Bool) async -> CGImage? {
        defer { pageCapturesInFlight.remove(key) }
        let version = capture.version, budget = pageCaptureDeadline
        guard let image = try? await ControlDeadline.shared.run(method: "preview.capture", deadline: .now + budget, { @MainActor in
            try await capture.request.image()
        }) else { return nil }
        let fitted = await PreviewImageCache.fit(image, PreviewImageCache.pagePixelSize)
        let blank = await ThumbnailStats.measure(fitted)?.isBlank == true
        guard accepts(), capture.commits == nil || browsers[key]?.tab.state.commits == capture.commits else { return nil } // no new document since it was asked: one may have dropped the picture (`onNewDocument`), and this one, maybe of the page it left, never comes back
        // Kept compressed, once per tab, for the tab's life: a hibernated Chromium tab wakes to it (fork API 24 pictures
        // no hidden page); decoded 640 px pictures in the 16 MB budget kept only about 14 pages' (fleet e2fb152d, 05f0ba3c).
        pageThumbnails.insertCompressingLater(fitted, for: key)  // nobody who waits for this picture waits for its encode
        pageThumbnailVersions[key] = blank ? nil : version; pageThumbnailURLs[key] = blank ? nil : capture.url
        if !blank { keepFrameOnDisk(image, for: key) }
        return fitted
    }

    /// The window holding `presenters` stopped being key (another window or
    /// app took the keyboard): each page they show on screen is captured
    /// once, so a hover from another window shows it (R131).
    /// Same scaling and staleness rules as the leave capture: the token is
    /// the page's current transition, so a hide, show or close before the
    /// capture lands drops it.
    func windowDidResignKey(presenters: [any SurfacePresenter]) {
        for presenter in presenters {
            for key in ledger.keys(ownedBy: ObjectIdentifier(presenter)) where ledger.isRendering(key) {
                guard let entry = browsers[key], !pagePictureIsCurrent(entry, key: key),
                      let generation = lifecycle.record(key)?.generation else { continue }
                capturePagePreview(entry, key: key, token: ContentLifecycle<String>.Token(generation))
            }
        }
    }
}

/// Browser pages' last pictures on disk (`BrowserPageFrames`), for the phones' tab overview and the next run's
/// cards. A restored tab's pane shows the page background until its page paints, as Chrome does (cmux#57419).
extension TabContentCache {
    /// A browser page that is not incognito.
    func keepsFrameOnDisk(_ key: String) -> Bool {
        guard let page = browsers[key]?.tab, page is CEFTab || page is WebKitTab else { return false }
        return !cef.stores.offTheRecord.isOffTheRecord(page.profileID) && browserTabs.privacy.permitsPersistence(for: key, incognito: browserTabs.isIncognitoTab(key))
    }
    /// Keeps a terminal's or chat's card picture on disk (`cardPictures`), never an incognito window's tab's.
    func keepCardPicture(_ image: CGImage, for key: String) { if !browserTabs.isIncognitoTab(key) { cardPictures?.save(image, for: key) } }
    func keepFrameOnDisk(_ image: CGImage, for key: String) {
        guard keepsFrameOnDisk(key), let width = browsers[key]?.tab.contentView.bounds.width else { return }
        pageFrames?.save(image, for: key, scale: BrowserPageFrames.scale(of: image, width: width))
    }

    /// The stand-in page of restored Chromium tab `tab` while its page is made; nil for a tab opened here.
    func restoringStandIn(_ tab: TabModel, url: URL?) -> DeferredBrowserTab? {
        guard !browserTabs.wasOpenedHere(tab), browsers[tab.id] == nil else { return nil }
        let page = DeferredBrowserTab(id: BrowserTabID(rawValue: tab.id), engine: .cef, profile: browserProfile?(tab.id) ?? .default, url: url,
                                      title: tab.titleText.isEmpty ? nil : tab.titleText, restoresPage: true,
                                      siteZoom: cef.stores.siteZoom, siteChrome: cef.stores.siteChrome)
        install(page, for: tab.id)
        return page
    }

    /// Whether `key` shows a restored tab's stand-in while its page is made (automation waits for the page).
    func isRestoring(_ key: String) -> Bool { (browsers[key]?.tab as? DeferredBrowserTab)?.restoresPage == true }

    /// The quit: the pages on screen are pictured (under the capture deadline) and written for the next launch.
    func savePageFramesForQuit() async {
        guard let pageFrames else { return }
        var images: [String: (image: CGImage, scale: Int)] = [:]
        // Every capture asked in this turn, so they run at once.
        let requests = shownPages.filter(keepsFrameOnDisk).compactMap { key in browsers[key].map { (key, $0.tab.beginThumbnail(), $0.tab.contentView.bounds.width) } }
        for (key, request, width) in requests {
            guard let image = try? await ControlDeadline.shared.run(method: "preview.capture", deadline: .now + pageCaptureDeadline, { @MainActor in
                try await request.image()
            }), await ThumbnailStats.measure(image)?.isBlank != true else { continue }
            images[key] = (image, BrowserPageFrames.scale(of: image, width: width))
        }
        await pageFrames.saveForQuit(images)
    }
}
