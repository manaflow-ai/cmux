import AppKit
import CmuxNextDesign
import QuartzCore

/// Matches the Shell browser toolbar and omnibar to the active website's live sampled header color
/// once the website has painted, while keeping tab switches instant and preventing stale pre-load flashes
/// on new tabs or across workspaces.
@MainActor
final class BrowserChromeSiteTheme {
    /// Captures every visual input read by ``applyToolbarSurfaces(animated:)`` so repeated
    /// `BrowserChromeView.render()` passes during a page load skip redundant layer, divider,
    /// button-corner, and address-field ink repaints when nothing visual changed.
    private struct SurfaceKey: Equatable {
        var activeARGB: UInt32?
        var inShellRow: Bool
        var isDividedBare: Bool
        var isToolbarHidden: Bool
        var showsNavigation: Bool
        var fieldOnly: Bool
        var isNewTabRow: Bool
        var scale: CGFloat
        var extensionCount: Int
        var toolbarButtonCount: Int
        var chromeTokens: AnyHashable
        var toolbarTokens: AnyHashable
        var appearanceName: NSAppearance.Name
        var hasToolbarLayer: Bool
        var hasAccessoryLayer: Bool
        var hasSeparatorLayer: Bool

        @MainActor
        init(chrome: BrowserChromeView, activeARGB: UInt32?) {
            self.activeARGB = activeARGB
            inShellRow = chrome.hosted.rowField.inRow && CornerFlush.isShellActive
            isDividedBare = OmnibarStyle.isDividedBare(chrome: chrome)
            isToolbarHidden = chrome.isToolbarHidden
            showsNavigation = chrome.showsNavigation
            fieldOnly = chrome.hosted.rowField.fieldOnly
            isNewTabRow = chrome.hosted.rowField.isNewTabRow
            scale = OmnibarStyle.scale(of: chrome)
            extensionCount = chrome.extensionSlot.arrangedSubviews.count
            toolbarButtonCount = chrome.toolbarButtons.arrangedSubviews.count
            chromeTokens = AnyHashable(chrome.themeTokens)
            toolbarTokens = AnyHashable(chrome.toolbar.themeTokens)
            appearanceName = chrome.effectiveAppearance.name
            hasToolbarLayer = chrome.toolbar.layer != nil
            hasAccessoryLayer = chrome.accessoryBar.layer != nil
            hasSeparatorLayer = chrome.separator.layer != nil
        }
    }

    private weak var chrome: BrowserChromeView?
    /// Child scope rooted on `toolbar` and `accessoryBar` so icons, URL text, badges, and hover fills
    /// automatically take high-contrast dark or light ink for the active website header color.
    private let toolbarScope: ThemeScope
    private let zoneDividers = BrowserToolbarZoneDividers()
    private var rootsAttached = false
    /// Currently applied opaque 0xAARRGGBB website header color; nil when using the theme's card surface.
    private(set) var activeARGB: UInt32?
    /// True during initial tab attach (`BrowserChromeView.attach`) so tab switches snap without crossfading.
    private(set) var isAttaching = false
    /// Inputs of the last full toolbar surface paint; nil forces the next `sync` to paint.
    private var lastSurfaceKey: SurfaceKey?
    /// Number of full toolbar surface paints executed (tests verify unchanged renders skip repaints).
    private(set) var surfaceRepaints = 0

    init(chrome: BrowserChromeView) {
        self.chrome = chrome
        toolbarScope = ThemeScope(level: .workspace, parent: chrome.themeScope)
    }

    func attachRoots() {
        guard !rootsAttached, let chrome else { return }
        rootsAttached = true
        toolbarScope.root(chrome.toolbar)
        toolbarScope.root(chrome.accessoryBar)
        zoneDividers.install(in: chrome)
    }

    func refreshDividers() {
        guard let chrome else { return }
        lastSurfaceKey = nil
        zoneDividers.refresh(for: chrome)
    }

    func reparent() {
        guard let chrome else { return }
        attachRoots()
        lastSurfaceKey = nil
        let parent = chrome.superview?.themeScope ?? chrome.window?.themeScope ?? .app
        toolbarScope.setParent(parent, animated: false)
    }

    func withInitialAttach(_ body: () -> Void) {
        let was = isAttaching
        isAttaching = true
        defer { isAttaching = was }
        body()
    }

    /// Resolves the active website header color for `chrome` right now, tracking `@Observable` tab and
    /// window-style properties so `BrowserChromeView.render()` re-runs when the page paints or style changes.
    private func resolvedARGB(for chrome: BrowserChromeView) -> UInt32? {
        let isShell = CornerFlush.isShellActive && TabLayoutStyle.current == .shell
        let sampled = chrome.tab.pageChromeARGB
        let state = chrome.tab.state
        guard isShell, !chrome.hosted.rowField.inRow, !chrome.hosted.rowField.isNewTabRow,
              !chrome.isAwaitingTab, state.loadError == nil else { return nil }
        guard PageBackground.isRealPage(state.url) else { return nil }
        if let hibernated = chrome.tab as? HibernatedBrowserTab {
            return hibernated.snapshotImage != nil ? hibernated.pageChromeARGB : nil
        }
        return sampled
    }

    /// Syncs `toolbarScope`, toolbar surfaces, and `onSiteChromeARGBChange` to the current tab's live header color.
    func sync(animated: Bool) {
        guard let chrome else { return }
        attachRoots()
        let next = resolvedARGB(for: chrome)
        guard next != activeARGB else {
            let key = SurfaceKey(chrome: chrome, activeARGB: activeARGB)
            if key != lastSurfaceKey {
                applyToolbarSurfaces(animated: false, key: key)
            }
            return
        }
        activeARGB = next
        toolbarScope.setSiteChromeOverride(argb: next, animated: animated)
        applyToolbarSurfaces(animated: animated)
        chrome.onSiteChromeARGBChange?(next)
    }

    /// Paints `toolbar`, `accessoryBar`, and `separator` ground with either the exact website header RGB
    /// or the theme's card surface, while `zoneDividers` overlays contrast-matched 1 px hairlines.
    func applyToolbarSurfaces(animated: Bool) {
        guard let chrome else { return }
        applyToolbarSurfaces(animated: animated, key: SurfaceKey(chrome: chrome, activeARGB: activeARGB))
    }

    private func applyToolbarSurfaces(animated: Bool, key: SurfaceKey) {
        guard let chrome else { return }
        lastSurfaceKey = key
        surfaceRepaints += 1
        chrome.performWithTheme {
            let surface = WindowBackdrop.current(chrome.themeTokens).panesPaintBackground ? Palette.surfaceBackground.cgColor : nil
            let inShellRow = key.inShellRow
            let siteCG = activeARGB.map(PageBackground.cgColor)
            let toolbarSurface = siteCG ?? Palette.surfaceOverride(.browserChrome)?.cgColor ?? surface
            chrome.layer?.backgroundColor = inShellRow ? nil : surface
            chrome.contentContainer.layer?.backgroundColor = inShellRow ? surface : nil
            paintBackground(inShellRow ? nil : toolbarSurface, on: chrome.toolbar.layer, animated: animated && !inShellRow)
            paintBackground(toolbarSurface, on: chrome.accessoryBar.layer, animated: animated)
            paintBackground(inShellRow ? nil : toolbarSurface, on: chrome.separator.layer, animated: animated && !inShellRow)
            chrome.contentContainer.layer?.borderColor = Palette.separator.cgColor
        }
        zoneDividers.refresh(for: chrome)
        OmnibarStyle.refreshToolbarButtonCorners(in: chrome)
        chrome.addressBar.field.repaintInk()
    }

    private func paintBackground(_ color: CGColor?, on layer: CALayer?, animated: Bool) {
        guard let layer, layer.backgroundColor != color else { return }
        if animated, let chrome, chrome.window != nil, Motion.canAnimate(in: chrome), let color {
            let from = layer.presentation()?.backgroundColor ?? layer.backgroundColor ?? NSColor.clear.cgColor
            _ = Motion.feedback.set(layer, "backgroundColor", to: color, fade: .hover, from: from)
        } else {
            layer.removeAnimation(forKey: "backgroundColor")
            Motion.feedback.transaction(nil) { layer.backgroundColor = color }
        }
    }
}
