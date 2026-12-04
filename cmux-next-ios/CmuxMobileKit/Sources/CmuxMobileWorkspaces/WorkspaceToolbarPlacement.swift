#if os(iOS)
import Foundation
import CmuxMobileDesign
import CmuxTabsKit

/// Where a workspace's chrome sits around its top bar: the developer switch `shell.toolbarPlacement`
/// (`CmuxMobilePreferences.Key.toolbarPlacement`), read live by WorkspaceScreen.
///
/// - `top`: one toolbar at the top. The page's ‹ › dock rests under Back, and the grid's New and
///   Done are its top row's trailing group (TabsKit `controlsEdge = .top`); nothing sits at the
///   bottom edge but the page's own composer or key bar.
/// - `bottom`: the thumb row at the bottom edge, as before: the dock on the bottom-left corner
///   and the grid's bottom bar (+, N Tabs, Done).
///
/// The page bar itself is at the top in both (Leo, 2026-11-23); the horizontal tabs live in it.
public enum WorkspaceToolbarPlacement: String, CaseIterable, Sendable {
    case top, bottom

    /// The placement `value` names; the build's default for nil or an unknown value.
    public static func named(_ value: String?) -> WorkspaceToolbarPlacement {
        value.flatMap(WorkspaceToolbarPlacement.init(rawValue:))
            ?? WorkspaceToolbarPlacement(rawValue: CmuxMobilePreferences.defaultToolbarPlacement) ?? .bottom
    }

    /// TabsKit's edge for the dock and the grid's controls.
    public var controlsEdge: TabsKitBarEdge { self == .top ? .top : .bottom }
}
#endif
