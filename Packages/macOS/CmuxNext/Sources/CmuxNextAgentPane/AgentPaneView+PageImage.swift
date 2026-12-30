public import AppKit
public import CmuxNextDaemon
import CmuxNextDesign

extension AgentPaneView {
    /// Finished off-main bitmap of the page (`AgentPageHibernation`, launch/document covers). Uses fast JPEG for
    /// opaque pages and alpha-preserving PNG (`clearAreaSnapshot`) for see-through Chromium panes.
    public func pageImage(for use: PagePictureCounts.Use) async -> NSImage? {
        let needsClearAreas = !snapshotKeepsClearAreas && !Self.pageIsOpaque(surfaceKind, in: self)
        pictureCounts.asked(use)
        let image = needsClearAreas ? await pageSnapshot(clearAreas: true) : await snapshotPage()
        let under = performWithTheme { AgentPaneTheme.underPageColor(themeTokens, surface: surfaceKind) }
        let keepsClearAreas = needsClearAreas ? (image?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.keepsClearPixels == true) : snapshotKeepsClearAreas
        guard let cover = await PageImageBackground.cover(image, color: under, pageIsOpaque: Self.pageIsOpaque(surfaceKind, in: self),
                                                          keepsClearAreas: keepsClearAreas) else { return nil }
        pictureCounts.drew(onMain: cover.drawnOnMain)
        return cover.image
    }

    /// A small picture of the page for a hover card (#51768), at most `maxPixelWidth` pixels wide: the page's
    /// clear-area-keeping picture (``PageWebView/picture(maxPixelWidth:)``, a PNG in Chromium) laid over the chat's own
    /// ground, the color the pane shows under its page. ``pageImage(for:)`` is a JPEG in Chromium: the chat page is clear
    /// over that ground, so its picture came out flat white (capture of 2026-11-23); nil when there is none.
    ///
    /// Where that ground is see-through (a glass window, a backdrop picture), the page is laid over what the window
    /// shows under the chat, as the window server composited it (``NSWindow/ownCapturePlan(of:)``): the card shows the
    /// chat's real background, not black (its clear pixels drawn without alpha) and not the card's own fill (Leo,
    /// 2026-11-27: "the only thing i wanted was that the thumbnail be fixed to reflect the actual bg instead of black
    /// screen"). That capture starts in this turn, while the chat still shows (a chat leaving the screen is pictured
    /// right before it hides), and runs off the main actor.
    public func cardPicture(maxPixelWidth: CGFloat) async -> CGImage? {
        pictureCounts.askedCard()
        let ground = performWithTheme { AgentPaneTheme.pageBackground(themeTokens, surface: surfaceKind, backgrounds: themeScope.surfaceBackgrounds) }
        let under = PageImageBackground.isOpaque(ground) ? nil : underPageCapture()
        let shot: CGImage?
        if let page { shot = await page.picture(maxPixelWidth: maxPixelWidth) } else {
            shot = await pageSnapshot()?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let shot else { return nil }
        if let under, let background = await under.value {
            return await Task.detached(priority: .userInitiated) { PageImageBackground.laid(shot, over: background) }.value
        }
        return PageImageBackground.flattened(shot, over: ground)
    }

    /// What this pane's window shows under the page, captured off the main actor (the window alone: Chromium draws
    /// the page in a child window, which it leaves out); nil when the pane is not in a window on screen.
    private func underPageCapture() -> Task<CGImage?, Never>? {
        let shown: NSView = page ?? webView
        guard let window, let plan = window.ownCapturePlan(of: shown.convert(shown.bounds, to: nil)) else { return nil }
        return Task.detached(priority: .userInitiated) { NSWindow.capture(plan) }
    }

    /// Whether a saved picture of a page (`AgentPaneLaunchImages`) may stand in for it under the
    /// pane: one that keeps clear pixels always, one with no alpha only when the page paints an
    /// opaque background. The draw side of ``pageImage(for:)``'s rule, so a picture an older version saved
    /// (a Chromium JPEG of a see-through page, black where the page is clear) is never drawn by the
    /// first launch after an update.
    ///
    /// - Parameters:
    ///   - image: The saved picture.
    ///   - newTab: Whether the page is a New Tab page (its tab's record, known before its view is
    ///     made: a launch that defers the tab draws its picture first).
    ///   - scope: The view whose theme scope the page shows in (its pane): a workspace's own
    ///     picture or glass makes its pages clear.
    public static func savedPictureCovers(_ image: NSImage, newTab: Bool, in scope: NSView) -> Bool {
        PageImageBackground.covers(image, pageIsOpaque: pageIsOpaque(newTab ? .newTabPage : .agentPane, in: scope))
    }

    /// Whether this pane's page background is transparent (wallpaper or glass): a saved picture
    /// and the live page must never be on screen together, or both text layers composite at once.
    public var isPageSeeThrough: Bool { !Self.pageIsOpaque(surfaceKind, in: self) }

    /// Same check evaluated in `scope` (e.g. `PaneContentView` before a newly built `AgentPaneView` joins its hierarchy).
    public static func isPageSeeThrough(newTab: Bool, in scope: NSView) -> Bool {
        !pageIsOpaque(newTab ? .newTabPage : .agentPane, in: scope)
    }

    /// Whether the page of `surface` paints an opaque background of its own in `scope`'s theme
    /// scope (`performWithTheme`).
    private static func pageIsOpaque(_ surface: SurfaceKind, in scope: NSView) -> Bool {
        scope.performWithTheme { PageImageBackground.isOpaque(AgentPaneTheme.pageBackground(scope.themeTokens, surface: surface, backgrounds: scope.themeScope.surfaceBackgrounds)) }
    }
}

extension AgentPaneLaunchImages {
    /// `key`'s last page (``takeCoveringPicture(_:newTab:size:appearance:in:)``), the picture alone.
    public func takeCovering(_ key: String, newTab: Bool, size: NSSize, appearance: NSAppearance.Name?, in scope: NSView) -> NSImage? {
        takeCoveringPicture(key, newTab: newTab, size: size, appearance: appearance, in: scope)?.image
    }

    /// `key`'s last page (``takePicture(_:size:appearance:where:)``) for a pane whose content area is `size`, with
    /// where its pixels go in that area (``AgentPagePicture``), when it may stand in for the page in `scope`
    /// (``AgentPaneView/savedPictureCovers(_:newTab:in:)``): a saved picture with no alpha over a page that is clear
    /// now (an older version's Chromium JPEG of a see-through page) is black where the page is clear, so it is nil
    /// and the pane shows its loading state instead. A picture that may not stand in stays kept.
    public func takeCoveringPicture(_ key: String, newTab: Bool, size: NSSize, appearance: NSAppearance.Name?, in scope: NSView) -> AgentPagePicture? {
        takePicture(key, size: size, appearance: appearance) { AgentPaneView.savedPictureCovers($0, newTab: newTab, in: scope) }
    }

    /// Encodes multiple visible launch frames concurrently off the main actor, using unfiltered PNG
    /// for clear-area frames (faster quit encode, smaller files, and ~2.5x faster launch decode).
    nonisolated static func encodeFramesForSave(_ frames: [String: CGImage]) async -> [String: Data] {
        await withTaskGroup(of: (String, Data?).self) { group in
            for (name, image) in frames {
                group.addTask {
                    let data = image.keepsClearPixels ? (image.unfilteredPNGData() ?? image.pageImageData()) : image.pageImageData()
                    return (name, data)
                }
            }
            var out: [String: Data] = [:]
            for await (name, data) in group { if let data { out[name] = data } }
            return out
        }
    }

    /// True when the front open restored window in `snapshot` shows a workspace whose active screen
    /// has a selected Chromium-backed tab (an agent chat or a Chromium browser tab), so CEF can
    /// start mapping and keychain preparation ahead of `firstFrame` even when `agent-pane-images/`
    /// was empty on the prior build.
    public nonisolated static func snapshotRestoresChromiumPage(_ snapshot: LaunchSnapshot?) -> Bool {
        guard let snapshot else { return false }
        let record: WindowRecord? = snapshot.windows.flatMap { document in
            let workspaces = Set(snapshot.tree.workspaces.map { $0.key?.rawValue ?? "handle:\($0.id.rawValue)" })
            return document.windows
                .filter { !$0.isClosed && ($0.page != nil || $0.workspaceKey.map { workspaces.contains($0.rawValue) } == true) }
                .min { $0.order < $1.order }
        }
        if record?.page != nil { return false }
        let workspace: WorkspaceSnapshot? = if let key = record?.workspaceKey?.rawValue {
            snapshot.tree.workspaces.first(where: { ($0.key?.rawValue ?? "handle:\($0.id.rawValue)") == key })
        } else {
            snapshot.tree.workspaces.first
        }
        guard let workspace else { return false }
        let screen = record?.screenID.flatMap { id in workspace.screens.first(where: { $0.resourceID == id }) }
            ?? workspace.screens.first
        guard let screen else { return false }
        for pane in screen.panes {
            let selectedID = pane.resourceID.flatMap { record?.selectedTabs[$0.rawValue] }
            let tab: TabSnapshot? = if let selectedID {
                pane.tabs.first(where: { $0.tabResourceID?.rawValue == selectedID })
            } else if pane.tabs.indices.contains(pane.activeTab) {
                pane.tabs[pane.activeTab]
            } else {
                pane.tabs.first
            }
            guard let tab else { continue }
            if tab.kind == .conversation { return true }
            if tab.kind == .browser, tab.browserEngine == "cef" { return true }
        }
        return false
    }
}
