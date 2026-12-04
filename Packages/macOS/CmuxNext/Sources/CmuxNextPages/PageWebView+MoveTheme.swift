import AppKit
import CmuxNextDesign

/// Where a page's theme was last built: its window, the scope it resolved there and its appearance. A move or an
/// appearance callback that finds the page in the same place builds nothing (``PageWebView/applyThemeAfterMove()``).
@MainActor
final class PageThemePlacement {
    private weak var window: NSWindow?
    private weak var scope: ThemeScope?
    private var appearance: NSAppearance.Name?
    #if DEBUG
    /// Each theme build of the page, with the function that asked for it (tests).
    var onBuild: ((StaticString) -> Void)?
    #endif

    /// `page` built its theme, asked by `caller`. A build in no window records nothing: that page takes its theme
    /// again when it joins one.
    func built(by caller: StaticString, page: NSView) {
        #if DEBUG
        onBuild?(caller)
        #endif
        guard let window = page.window else { return }
        (self.window, scope, appearance) = (window, page.themeScope, page.effectiveAppearance.name)
    }

    /// Whether `page`, in a window, is where its theme was last built.
    func holds(_ page: NSView) -> Bool {
        guard let window = page.window else { return false }
        return window === self.window && page.themeScope === scope && page.effectiveAppearance.name == appearance
    }

    /// The page left its window: while it was out, its window's scope could change unheard (its theme follower
    /// follows the app's scope then), so the join builds again.
    func forget() {
        (window, scope, appearance) = (nil, nil, nil)
    }
}

extension PageWebView {
    /// A move into a window, out of one or inside one, or an appearance change: builds the theme once the page is
    /// in a window whose window, scope or appearance is not the one the theme was last built in. One move sends the
    /// window callback and the superview callback (and the appearance one when it changes) in an order this does not
    /// rely on: the first that finds the page placed anew builds, the next ones find the same place. A page in no
    /// window builds nothing; it takes its theme when it joins one, as its owed theme waits for then
    /// (``PageShownPushes/pushTheme()``). A theme change in place comes through the theme follower, not here.
    func applyThemeAfterMove(caller: StaticString = #function) {
        guard window != nil else { return themePlacement.forget() }
        guard !themePlacement.holds(self) else { return }
        applyTheme(caller: caller)
    }
}
