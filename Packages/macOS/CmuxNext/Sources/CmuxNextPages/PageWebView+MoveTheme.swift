import AppKit
import CmuxNextDesign

/// Where a page's theme was last built: its window (or none), the scope it resolved there and its appearance. A move
/// or an appearance callback that finds the page in the same place builds nothing (``PageWebView/applyThemeAfterMove()``).
@MainActor
final class PageThemePlacement {
    /// A place is recorded: a page in a superview built its theme, and has not left its superview since.
    private var placed = false
    private weak var window: NSWindow?
    private weak var scope: ThemeScope?
    private var appearance: NSAppearance.Name?
    #if DEBUG
    /// Each theme build of the page, with the function that asked for it (tests).
    var onBuild: ((StaticString) -> Void)?
    #endif

    /// `page` built its theme, asked by `caller`. A build in no superview records no place: that page takes its
    /// theme again when it joins one.
    func built(by caller: StaticString, page: NSView) {
        #if DEBUG
        onBuild?(caller)
        #endif
        guard page.superview != nil else { return forget() }
        (placed, window, scope, appearance) = (true, page.window, page.themeScope, page.effectiveAppearance.name)
    }

    /// Whether `page` is where its theme was last built: the same window or none, scope and appearance.
    func holds(_ page: NSView) -> Bool {
        placed && page.window === window && page.themeScope === scope && page.effectiveAppearance.name == appearance
    }

    /// The page left its superview: while it was out, its next place's scope could change unheard (its theme follower
    /// follows the app's scope then), so the join builds again.
    func forget() {
        (placed, window, scope, appearance) = (false, nil, nil, nil)
    }
}

extension PageWebView {
    /// A move into a superview, out of one or inside one, into a window or out of one, or an appearance change:
    /// builds the theme once the page is in a superview and its window (or none), the scope it resolves there or its
    /// appearance is not the one the theme was last built in. A page made before it joins its workspace builds in the
    /// workspace's scope at the join, window or not, so its document-start theme is that scope's before its first
    /// frame (``refreshDocumentStartTheme(script:)``). One move sends the window callback and the superview callback
    /// (and the appearance one when it changes) in an order this does not rely on: the first that finds the page
    /// placed anew builds, the next ones find the same place. A page in no superview builds nothing; it takes its
    /// theme when it joins one, as its owed theme waits for then (``PageShownPushes/pushTheme()``). A theme change in
    /// place comes through the theme follower, not here.
    func applyThemeAfterMove(caller: StaticString = #function) {
        guard let superview else { return themePlacement.forget() }
        // In the middle of a move out of a window: the page has left it while its superview is still in it. The
        // superview callback of that move places it.
        if window == nil, superview.window != nil { return }
        guard !themePlacement.holds(self) else { return }
        applyTheme(caller: caller)
    }
}
