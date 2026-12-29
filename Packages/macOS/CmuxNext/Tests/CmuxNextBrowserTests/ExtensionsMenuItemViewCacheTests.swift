import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct ExtensionsMenuItemViewCacheTests {
    @Test func skipsIdenticalApplyPinAndLayoutPasses() {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        let info = BrowserExtensionInfo(id: "ext-1", name: "Password Manager", location: .webstore, hasAction: true, isPinned: false)
        let row = ExtensionsMenuItemView(info: info, icon: icon, access: .thisSite, canPin: true, hasSidePanel: false)
        var stateApplies = 0
        var pinWrites = 0
        var layoutPasses = 0
        row.onApplyState = { stateApplies += 1 }
        row.onSetPinnedWrite = { pinWrites += 1 }
        row.onLayoutPass = { layoutPasses += 1 }

        row.apply(info, icon: icon, access: .thisSite, canPin: true, hasSidePanel: false)
        #expect(stateApplies == 0)
        #expect(pinWrites == 0)

        row.setPinned(false)
        #expect(pinWrites == 0)

        row.layout()
        #expect(layoutPasses == 1)
        row.layout()
        #expect(layoutPasses == 1)

        var pinnedInfo = info
        pinnedInfo.isPinned = true
        row.apply(pinnedInfo, icon: icon, access: .thisSite, canPin: true, hasSidePanel: true)
        #expect(stateApplies == 1)
        #expect(pinWrites == 1)

        row.layout()
        #expect(layoutPasses == 2)

        // Optimistic togglePin() followed by authoritative apply() reverting pin must resync pinButton.
        row.togglePin()
        #expect(pinWrites == 2)
        #expect(row.pinButton.isSelected == false)

        row.apply(pinnedInfo, icon: icon, access: .thisSite, canPin: true, hasSidePanel: true)
        #expect(stateApplies == 2)
        #expect(pinWrites == 3)
        #expect(row.pinButton.isSelected == true)
    }
}
