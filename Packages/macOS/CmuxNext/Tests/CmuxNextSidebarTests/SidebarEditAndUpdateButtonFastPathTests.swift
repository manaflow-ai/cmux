import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarEditAndUpdateButtonFastPathTests {
    @Test func updateButtonDeduplicatesConfigureAndCachesLayout() {
        let button = SidebarUpdateButton(frame: NSRect(x: 0, y: 0, width: 180, height: 26))
        button.configure(title: "Restart to Update", enabled: true, help: "Install update")
        button.layoutSubtreeIfNeeded()
        let firstKey = button.appliedLayoutKey
        #expect(firstKey != nil)

        button.needsLayout = false
        button.needsDisplay = false
        button.configure(title: "Restart to Update", enabled: true, help: "Install update")
        #expect(!button.needsLayout)
        #expect(!button.needsDisplay)

        button.layout()
        #expect(button.appliedLayoutKey == firstKey)

        button.configure(title: "Installing…", enabled: false, help: nil)
        #expect(button.needsLayout)
        #expect(button.needsDisplay)
        button.layoutSubtreeIfNeeded()
        #expect(button.appliedLayoutKey != firstKey)
    }

    @Test func editBarCachesLayoutKeyAcrossRepeatPasses() {
        let bar = SidebarEditBar()
        bar.frame = NSRect(x: 0, y: 0, width: 220, height: 32)
        bar.layoutSubtreeIfNeeded()
        let firstKey = bar.appliedLayoutKey
        #expect(firstKey != nil)

        bar.layout()
        #expect(bar.appliedLayoutKey == firstKey)

        bar.frame = NSRect(x: 0, y: 0, width: 260, height: 32)
        bar.layoutSubtreeIfNeeded()
        #expect(bar.appliedLayoutKey != firstKey)
    }

    @Test func spaceComposerRowSkipsDisplayOnWidthOnlyResizeAndNonInteractiveHover() {
        let row = SpaceComposerRow(frame: NSRect(x: 0, y: 0, width: 200, height: 34))
        row.needsDisplay = false
        row.setFrameSize(NSSize(width: 240, height: 34))
        #expect(!row.needsDisplay)

        row.setFrameSize(NSSize(width: 240, height: 44))
        #expect(row.needsDisplay)

        row.needsDisplay = false
        let event = NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil
        )
        if let event {
            row.mouseEntered(with: event)
            #expect(!row.needsDisplay)
            row.onPress = { _ in }
            row.mouseEntered(with: event)
            #expect(row.needsDisplay)
        }
    }
}
