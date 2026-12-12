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
    ///   page's address row at the bottom still pages, as Safari's address bar swipes between tabs.
    /// - Every other page (a terminal, an agent chat, Screen Sharing, a tab still connecting)
    ///   pages from anywhere TabsKit allows.
    static func allows(kind: WorkspaceTab.Kind?, onAccessory: Bool, inKeptRegion: Bool) -> Bool {
        guard !inKeptRegion else { return false }
        switch kind {
        case .browser?, .simulator?: return onAccessory
        case .agent?, .terminal?, nil: return true
        }
    }
}

extension WorkspaceTabsSource {
    public func allowsContentPaging(_ touch: TabsKitPagingTouch) -> Bool {
        let kept = touch.window.map { NavigationPopExclusion.shared.excludes(touch.location, in: $0) } ?? false
        // The Screen Sharing tab is this phone's own (a list of Macs): no Mac tab kind.
        let kind = touch.tab.id == Self.screenSharingTabID ? nil : workspaceTab(touch.tab.id)?.kind
        return WorkspaceContentPaging.allows(kind: kind, onAccessory: touch.isOnAccessory, inKeptRegion: kept)
    }
}
#endif
