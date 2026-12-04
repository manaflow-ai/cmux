import Foundation

extension DevSwitch {
    /// One gesture to any tab of the strip, the last tab and New Tab included (CmuxTabsKit
    /// `TabsKitQuickSlide`; WorkspaceScreen reads it). Release builds default to off in code.
    public static let tabsQuickSlide = DevSwitch("tabs.quickSlide", title: "Quick Slide", default: "dock", [
        "dock": "Fisheye dock", "scrub": "Hold-and-scrub strip", "rail": "Edge index rail",
        "drop": "Pull-down tab drawer", "fling": "Momentum fling", "off": "Off",
    ])
}
