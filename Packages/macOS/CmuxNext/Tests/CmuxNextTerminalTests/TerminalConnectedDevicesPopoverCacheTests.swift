import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Testing

@MainActor
@Suite("TerminalConnectedDevicesPopover cache", .serialized, .closesItsWindows)
struct TerminalConnectedDevicesPopoverCacheTests {
    @Test func skipsDuplicateCardThemeAndPlacementAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x151518),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let anchor = NSView(frame: NSRect(x: 380, y: 280, width: 80, height: 24))
        host.addSubview(anchor)
        window.contentView = host
        window.orderFront(nil)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let popover = TerminalConnectedDevicesPopover()
        defer {
            popover.close()
            window.close()
        }

        var themes = 0
        var places = 0
        popover.onApplyCardTheme = { themes += 1 }
        popover.onPlacePopup = { places += 1 }

        #expect(popover.show(relativeTo: anchor))
        #expect(themes == 1)
        #expect(places == 1)

        popover.resize()
        #expect(places == 1)

        #expect(popover.show(relativeTo: anchor))
        #expect(themes == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        #expect(popover.show(relativeTo: anchor))
        #expect(themes == 2)
    }
}
