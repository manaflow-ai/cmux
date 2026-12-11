#if os(iOS)
import Foundation
import CmuxMobileDesign
import CmuxTabsKit

/// Where a workspace's chrome sits around its top bar: the developer switch `shell.toolbarPlacement`
/// (`CmuxMobilePreferences.Key.toolbarPlacement`), read live by WorkspaceScreen.
///
/// - `top`: one toolbar at the top. The page's ‹ › dock rests under Back (TabsKit
///   `controlsEdge = .top`), so nothing on a page sits at the bottom edge but its own composer or
///   key bar.
/// - `bottom`: the page's dock on the bottom-left corner, as before.
///
/// The tab grid keeps Safari's bottom bar, (+) bottom-left, "N Tabs" and Done, in both (Aziz,
/// 2026-12-04: "the position of the + shouldn't have been changed; it should remain in the bottom left").
///
/// The page bar itself is at the top in both (Leo, 2026-11-23); the horizontal tabs live in it.
public enum WorkspaceToolbarPlacement: String, CaseIterable, Sendable {
    case top, bottom

    /// The placement `value` names; the build's default for nil or an unknown value.
    public static func named(_ value: String?) -> WorkspaceToolbarPlacement {
        value.flatMap(WorkspaceToolbarPlacement.init(rawValue:))
            ?? WorkspaceToolbarPlacement(rawValue: CmuxMobilePreferences.defaultToolbarPlacement) ?? .bottom
    }

    /// TabsKit's edge for the page's dock.
    public var controlsEdge: TabsKitBarEdge { self == .top ? .top : .bottom }
}
#endif
