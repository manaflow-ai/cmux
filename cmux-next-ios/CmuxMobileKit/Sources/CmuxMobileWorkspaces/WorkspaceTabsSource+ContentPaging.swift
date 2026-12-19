#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import UIKit

/// Where a sideways swipe on a workspace's page moves to the tab beside it (T33; Aziz, 2026-12-05:
/// "rex terminal on ios lets me move between pages via horizontal paging gestures. not just via the
/// top toolbar drags"). TabsKit already keeps the leading edge for the back swipe, the top bar for
/// the strip, text being edited for its caret and selection, a held press for its menu, and a scroll
/// view that can still scroll that way (a code block, a table) for itself (`ContentPaging`). This
/// is the workspace's part: what only it knows.
enum WorkspaceContentPaging {
    /// Whether a page swipe may start on a tab of `kind`, on its row above the toolbar
    /// (`onAccessory`) or on its page, in a region that keeps its own sideways drags or not.
    ///
    /// - The terminal's key row and joystick keep their drags anywhere (`NavigationPopExclusion`,
    ///   the region the back swipe leaves them too).
    /// - A web page (this iPhone's or the Mac's streamed one) and a streamed simulator keep sideways
    ///   drags on the page: a carousel, a map, a slider or the simulated phone's own swipe takes
    ///   touches UIKit cannot see, and the streamed page and simulator send them to the Mac. A web
    ///   page's address row at the bottom still pages, as Safari's address bar swipes between tabs:
    ///   every tab's bottom bar pages (`onBottomBar`), whatever its page keeps.
    /// - Every other page (a terminal, an agent chat, Screen Sharing, a tab still connecting)
    ///   pages from anywhere TabsKit allows.
    static func allows(kind: WorkspaceTab.Kind?, onBottomBar: Bool, inKeptRegion: Bool) -> Bool {
        guard !inKeptRegion else { return false }
        switch kind {
        case .browser?, .simulator?: return onBottomBar
        case .agent?, .terminal?, nil: return true
        }
    }

    /// Whether a tab of `kind` draws its bottom bar inside its page (a terminal's key row and
    /// composer, UIKit views it marks in `PageBottomBar`), rather than in its row above the toolbar.
    static func drawsBarInPage(_ kind: WorkspaceTab.Kind?) -> Bool {
        kind == .terminal
    }
}

extension WorkspaceTabsSource {
    public func allowsContentPaging(_ touch: TabsKitPagingTouch) -> Bool {
        let kept = touch.window.map { NavigationPopExclusion.shared.excludes(touch.location, in: $0) } ?? false
        // The Screen Sharing tab is this phone's own (a list of Macs): no Mac tab kind.
        let kind = touch.tab.id == Self.screenSharingTabID ? nil : workspaceTab(touch.tab.id)?.kind
        return WorkspaceContentPaging.allows(kind: kind, onBottomBar: touch.isOnBottomBar, inKeptRegion: kept)
    }

    /// A terminal's dock (its key row and composer) is its bottom bar; every other kind's bar is its
    /// row above the toolbar, which TabsKit measures itself.
    public func bottomBarFrame(for tab: TabsKitTab, in window: UIWindow?) -> CGRect? {
        guard tab.id != Self.screenSharingTabID, WorkspaceContentPaging.drawsBarInPage(workspaceTab(tab.id)?.kind),
              tab.id == activeTabID else { return nil }
        return PageBottomBar.shared.frame(in: window)
    }
}
#endif
