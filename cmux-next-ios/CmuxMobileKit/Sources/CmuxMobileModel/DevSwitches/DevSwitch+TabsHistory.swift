import Foundation

extension DevSwitch {
    /// Where a web tab's page back and forward live (CmuxTabsKit `TabsKitHistoryStyle`; the Thumb Dock ships).
    public static let tabsHistory = DevSwitch("tabs.history", title: "Tab History", default: "dock", [
        "dock": "Thumb Dock", "today": "Today", "split": "Split Back", "address": "Address Pill", "hold": "Hold Back",
    ])
}
