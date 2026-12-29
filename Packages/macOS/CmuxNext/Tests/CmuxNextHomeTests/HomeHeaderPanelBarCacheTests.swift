import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeHeaderPanelBarCacheTests {
    @Test func diffsPerButtonUpdatesAndCachesLayoutPasses() {
        let bar = HomeHeaderPanelBar(frame: NSRect(x: 0, y: 0, width: 60, height: 32))
        var buttonSyncs = 0
        var layoutPasses = 0
        bar.onButtonSync = { buttonSyncs += 1 }
        bar.onLayoutPass = { layoutPasses += 1 }

        let initial = [
            HomeHeaderPanelItem(id: "files", symbol: "folder", label: "Files", shortcut: "⌥⌘1", isOn: false),
            HomeHeaderPanelItem(id: "inspector", symbol: "sidebar.right", label: "Inspector", shortcut: "⌥⌘2", isOn: false),
        ]
        bar.set(initial)
        #expect(buttonSyncs == 2)
        bar.layout()
        #expect(layoutPasses == 1)

        // Repeat set and layout with unchanged items and height are no-ops.
        bar.set(initial)
        bar.layout()
        #expect(buttonSyncs == 2)
        #expect(layoutPasses == 1)

        // Toggling a single item only syncs that one button and keeps existing frames valid.
        var toggled = initial
        toggled[1].isOn = true
        bar.set(toggled)
        #expect(buttonSyncs == 3)
        bar.layout()
        #expect(layoutPasses == 1)

        // Changing height invalidates cached layout once.
        bar.frame = NSRect(x: 0, y: 0, width: 60, height: 40)
        bar.layout()
        bar.layout()
        #expect(layoutPasses == 2)

        // Adding a button rebuilds and invalidates layout.
        var expanded = toggled
        expanded.append(HomeHeaderPanelItem(id: "info", symbol: "info.circle", label: "Info", isOn: false))
        bar.set(expanded)
        bar.layout()
        #expect(layoutPasses == 3)
    }
}
