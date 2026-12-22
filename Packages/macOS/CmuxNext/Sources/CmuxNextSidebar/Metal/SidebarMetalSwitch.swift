import AppKit
import CmuxNextDesign
import Foundation

/// Whether the sidebar's list draws with Metal (`SidebarMetalList`): `CMUX_METAL_LIST=1` at launch, or the
/// `sidebar.metalList` tunable (Debug Settings, the palette's tunables). Off, the list is today's views alone: no Metal
/// view, no template, no hook does anything (`SidebarListView.metal` is nil).
enum SidebarMetalSwitch {
    /// The launch switch, read once: `CMUX_METAL_LIST=1`, or a list bench launch for the Metal list
    /// (`CMUX_LIST_BENCH_RENDERER=metal`, reports/metal-sidebar/PLAN.md).
    static let launchedOn: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["CMUX_METAL_LIST"] == "1" || environment["CMUX_LIST_BENCH_RENDERER"] == "metal"
    }()

    /// The switch now.
    @MainActor static func isOn() -> Bool { launchedOn || SidebarTunables.metalList.value }
}
