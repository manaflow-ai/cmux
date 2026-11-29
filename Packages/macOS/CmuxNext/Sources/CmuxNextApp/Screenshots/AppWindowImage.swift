import AppKit
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextHome
import CmuxNextPages
import CmuxNextRemoteView
import CmuxNextScreenshots
import CmuxNextTabs
import WebKit

/// One of this app's main windows as on screen, for `cmux window|pane|tab
/// screenshot`: the window server's image of the window and its Chromium
/// page windows (``NSWindow/screenshotImage(includeChild:)``: Ghostty's
/// Metal terminals and WebKit pages included, no Screen Recording grant,
/// background and covered windows too), then Chromium's own image of each
/// shown page painted over its page area (without the grant the window
/// server leaves out what Chromium's GPU process draws), then the overlay
/// panels, open menus and the app's other windows above the content. Nothing is focused, raised or
/// activated.
@MainActor
struct AppWindowImage {
    let services: AppServices

    /// The window's image at its backing scale, raw: only a person's own run in the app gets
    /// this (``ActionInvocation/isPersonsOwnRun``). An agent's or a script's run goes through
    /// ``maskedCapture(_:)``, which covers every page area and chat. `overlays: false`: no panels, menus or other windows (stage 0's saved frame).
    /// - Throws: ``WindowScreenshotFailure`` when the window server gives no image.
    func capture(_ window: NSWindow, overlays: Bool = true) async throws -> CGImage {
        let base = try await window.screenshotImage(includeChild: WindowOverlayHost.isPageWindow)
        var layers = await Self.pageLayers(in: window, services: services).layers
        // The panel and floating-window captures run off the main actor too; main reads only their window numbers.
        if overlays, let panels = await window.childWindowsImage(includeChild: { !WindowOverlayHost.isPageWindow($0) }) {
            layers.append(.window(panels))
        }
        if overlays, let floating = await window.floatingWindowsImage() { layers.append(.window(floating.image)) }
        // The full-resolution redraw runs off the main actor.
        return await WindowImageLayer.compositedOffMain(base: base, windowSize: window.frame.size, layers: layers) ?? base
    }

    /// Chromium's own image of each Chromium page shown in `window` (browser tabs, then the app's React pages),
    /// as layers over its page area; a page that gives none (its renderer waits in an alert, a confirm, a prompt
    /// or Leave site) shows the not-captured stripes there, never the window server's blank pixels (a black page,
    /// while the screen shows the page behind the dialog). A page asking Leave site is not asked: no image comes.
    /// - Returns: The layers, how many pages there are, and how many gave no image.
    static func pageLayers(in window: NSWindow, services: AppServices, skip: Bool = false) async -> (layers: [WindowImageLayer], pages: Int, failed: Int) {
        var layers: [WindowImageLayer] = [], pages = 0, failed = 0
        for source in skip ? [] : pageSources(in: window, services: services) {
            let image = await source.image()
            pages += 1; if image == nil { failed += 1 }
            layers += WindowImageLayer.chromiumPage(image, source.rect, holes: source.holes, clip: source.clip, devTools: await source.devTools())
        }
        return (layers, pages, failed)
    }

    /// The Chromium pages `window` shows (``pageLayers(in:services:skip:)``, the launch recorder's ``PagePictures``):
    /// its panes' browser tabs (the page's area beside a docked DevTools, which has its own layer), then React pages on
    /// the Chromium engine (the agent page, Settings; a chat leaves its pane's tabs uncovered). A browser page asking
    /// Leave site is not asked for an image: its renderer waits in the dialog.
    static func pageSources(in window: NSWindow, services: AppServices) -> [ChromiumPageSource] {
        let panes = services.windows.controllers.first { $0.window === window }?.content?.panes.values.map { $0 } ?? []
        return panes.compactMap { pane -> (CEFTab, NSRect)? in
            guard case .browser(let entry)? = pane.currentContent, let page = entry.tab as? CEFTab, page.contentView.window === window,
                  !page.contentView.isHiddenOrHasHiddenAncestor else { return nil }
            let rect = page.devToolsDiagnosticFrames.map { window.convertFromScreen($0.page) } ?? page.contentView.convert(page.contentView.bounds, to: nil)
            return rect.width > 0 && rect.height > 0 ? (page, rect) : nil
        }.map { page, rect in
            ChromiumPageSource(id: ObjectIdentifier(page), rect: rect, holes: page.pageWindowHoles.map { page.contentView.convert($0, to: nil) },
                               clip: page.pageWindowClip, image: { page.pendingPrompts.contains { $0.kind.isBeforeUnload } ? nil : try? await page.snapshot() },
                               devTools: { await page.dockedDevToolsPicture() })
        } + PageRegistry.shownChromiumPages(in: window).map { page, rect in
            ChromiumPageSource(id: ObjectIdentifier(page), rect: rect, holes: page.chromiumWindowHoles, clip: page.chromiumWindowClip,
                               image: { await page.chromiumImage() }, devTools: { await page.chromiumDevTools() })
        }
    }

    /// The window for an agent or a script, with every browser page and chat masked
    /// (``ScreenshotMask``): the window alone, without its child and floating windows (an
    /// overlay, hover card, drag ghost or menu can show a page) and without Chromium's browser
    /// pages (their pixels are only in their child windows), then the app's own Chromium pages
    /// painted in, then the masks on top. It fails closed: a mask that cannot be painted, or a
    /// window that keeps animating or resizing, refuses the capture instead of giving its pixels.
    /// - Returns: The image, how many areas it masks, and each area's name and frame in window
    ///   coordinates (``ScreenshotMask/Rules/name``), so the result can say what is grey.
    /// - Throws: ``WindowScreenshotFailure`` or ``ScreenshotMask/Failure``.
    static func maskedCapture(_ window: NSWindow) async throws -> (image: CGImage, masked: Int, areas: [ScreenshotMask.Area]) {
        for _ in 0..<ScreenshotMask.attempts {
            let sampler = ScreenshotMask.Sampler(window: window, rules: .app)
            defer { sampler.stop() }
            await ScreenshotMask.waitToSettle()
            let base = try await window.screenshotImage(includeChild: { _ in false })
            var layers: [WindowImageLayer] = []
            for (page, rect) in PageRegistry.shownChromiumPages(in: window) where !ScreenshotMask.isCovered(page, rules: .app) {
                guard let image = await page.chromiumImage() else { continue }
                layers += WindowImageLayer.chromiumPage(image, rect, holes: page.chromiumWindowHoles, clip: page.chromiumWindowClip, devTools: await page.chromiumDevTools()) // a chat leaves its pane's tabs uncovered
            }
            // The last reading follows the last await, so nothing changes before the paint.
            sampler.stop()
            let mask = sampler.mask
            guard mask.isSettled else { continue }
            layers += mask.regions.map(WindowImageLayer.mask)
            guard let image = WindowImageLayer.composite(base: base, window: window, layers: layers) else {
                if mask.regions.isEmpty { return (base, 0, []) }
                throw ScreenshotMask.Failure.unmaskable
            }
            return (image, mask.regions.count, mask.areas)
        }
        throw ScreenshotMask.Failure.unsettled
    }
}

extension ScreenshotMask.Rules {
    /// What an agent's or a script's capture of a window covers: every browser page area, every
    /// chat and conversation, and every app page not known to show nothing secret. A page's
    /// pixels reach automation only through the browser host's guarded capture (`cmux browser
    /// page screenshot`, which hides the secrets sessions typed), and a chat's text only through
    /// `cmux agents chat read`, which masks secrets; a window capture masks them whole. App pages
    /// are masked unless listed in ``ScreenshotMask/shownAppPages``, so a new page is masked
    /// until someone checks it.
    static let app = ScreenshotMask.Rules(
        covers: ScreenshotMask.covers,
        area: { view in
            // A browser pane whole, its toolbar and tab strip included: the address bar shows a URL, which can carry a
            // token or a one-time link, and the title and the badges come from the page (#23983). It is an `area`, not a
            // `covers`, so `read` still descends and sees a page whose pixels moved out from under the mask. A pane hidden
            // while the capture runs stays masked: the mask is every reading's, and the screen lags the view tree by less
            // than ``ScreenshotMask/settle``, the wait between the first reading and the capture.
            if let chrome = view as? BrowserChromeView { return chrome }
            // PaneContentView keeps the tab strip beside the browser chrome; its titles, badges and page-derived labels can
            // carry the page's secrets, so it is its own area and no window or pane crop shows it.
            if let strip = view as? TabStripView { return strip }
            // A chat's last frame, drawn under the pane's content until its page paints (hidden: replaced by the content).
            guard let launch = (view as? PaneContentView)?.launchImageView, !launch.isHidden else { return nil }
            return launch
        },
        isAppPage: { $0 is PageWebView },
        coversContents: { $0 is BrowserChromeView },
        name: ScreenshotMask.areaName
    )
}

extension ScreenshotMask {
    /// What a masked area is, as the capture's `masked_areas` names it: `home` for every Home view,
    /// `chat` for an agent chat or its launch frame, `browser` for a browser pane, its page or a stray web view,
    /// `tab-strip` for a pane's tab strip, `remote-screen` for another machine's picture, `page:<id>` for an app page.
    static func areaName(_ view: NSView) -> String {
        if let page = view as? PageWebView { return "page:\(page.descriptor.id)" }
        if let tab = view as? InternalPageView { return tab.page == .homeDock || tab.page == .homeTab ? "home" : "page:\(tab.page.rawValue)" }
        if view is HomeHostView || view is TopHomePageView || view is HomeNewMessageView || view is HomeDockSwitchView
            || view is HomeSidebarView || view is HomeNativeTranscriptView { return "home" }
        if view is AgentPaneView { return "chat" }
        if view is RemoteVideoView { return "remote-screen" }
        if view is TabStripView { return "tab-strip" }
        if view is BrowserChromeView || BrowserChromeView.isPageContent(view) || view is WKWebView { return "browser" }
        // A pane's launch image is the only other area (``Rules/app``): a chat's last frame.
        if sequence(first: view, next: \.superview).contains(where: { ($0 as? PaneContentView)?.launchImageView === view }) { return "chat" }
        return "area"
    }
}

extension ScreenshotMask {
    /// The app pages a capture shows: they hold no secret, chat or browsing data, and nothing an
    /// agent cannot read another way (files, diffs, keys, the changelog). Every other app page
    /// (Settings with its key fields, Passwords, History, Home Channels, Home Messages, the agent page, Agent
    /// Activity's screen frames, the Chief's pages) is masked.
    static let shownAppPages: Set<String> = [
        "cmux.keybindings", "cmux.changelog", "cmux.icon-picker", "cmux.apps", "cmux.diff", "cmux.markdown", "cmux.editor",
        "cmux.files", "cmux.debug-settings",
    ]

    /// The native page tabs (``InternalPageView`` whose content is not a ``PageWebView``) a
    /// capture shows, by ``InternalPageID``: the same checked pages as ``shownAppPages``, and Mac Screen, whose cards
    /// (Couldn't connect, Try Again) show while the other Mac's picture is masked (``covers(_:)``: Leo 2026-11-21, "our
    /// screen shared scren look slike ass"; masked whole, a failed share was flat gray). Every other native page (Phone
    /// frames, Passwords, History, Stashed, Inbox, Mobile Pairing's code, the Chief's pages, a new page) is masked whole.
    static let shownNativePages: Set<String> = [
        "keybindings", "changelog", "diff", "files", "files-pane", "find-pane", "markdown", "editor", "debug-settings", "mac-screen",
    ]

    /// Whether a capture covers `view` whole: a browser tab's page, an agent chat, a Home
    /// conversation, list or draft, an app page not in ``shownAppPages``, a native page tab not in ``shownNativePages``
    /// or another machine's picture (``RemoteVideoView``, on any page). Any other web view is
    /// covered unless a shown app page holds it (``ScreenshotMask/read(_:rules:)``).
    static func covers(_ view: NSView) -> Bool {
        if let page = view as? PageWebView { return !shownAppPages.contains(page.descriptor.id) }
        if view is RemoteVideoView { return true }
        // A web page tab is judged by its PageWebView above; a native one by its page id here.
        if let tab = view as? InternalPageView, !(tab.content is PageWebView) { return !shownNativePages.contains(tab.page.rawValue) }
        return BrowserChromeView.isPageContent(view) || view is AgentPaneView || view is HomeHostView || view is TopHomePageView
            || view is HomeNewMessageView || view is HomeDockSwitchView || view is HomeSidebarView || view is HomeNativeTranscriptView
    }
}
