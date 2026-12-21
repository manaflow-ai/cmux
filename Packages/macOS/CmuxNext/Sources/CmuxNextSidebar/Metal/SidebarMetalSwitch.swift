import AppKit
import CmuxNextDesign
import Foundation

/// Whether the sidebar's list draws with Metal (`SidebarMetalList`): `CMUX_METAL_LIST=1` at launch, or the
/// `sidebar.metalList` tunable (Debug Settings, the palette's tunables). Off, the list is today's views alone: no Metal
/// view, no template, no hook does anything (`SidebarListView.metal` is nil).
enum SidebarMetalSwitch {
    /// The launch switch, read once.
    static let launchedOn: Bool = ProcessInfo.processInfo.environment["CMUX_METAL_LIST"] == "1"

    /// The switch now.
    @MainActor static func isOn() -> Bool { launchedOn || SidebarTunables.metalList.value }
}
