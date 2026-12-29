import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteModeToggleCacheTests {
    @Test func cachesUpdateAcrossIdenticalModeAndColorsAndInvalidatesOnChange() {
        _ = NSApplication.shared
        let toggle = RemoteModeToggle(frame: NSRect(x: 0, y: 0, width: 140, height: 26))
        var updates = 0
        toggle.onApplyUpdate = { updates += 1 }

        var colors = RemotePaneColors()
        toggle.update(selected: .view, colors: colors)
        #expect(updates == 1)

        // Identical mode and colors hit cache.
        toggle.update(selected: .view, colors: colors)
        #expect(updates == 1)

        // Mode flip invalidates once.
        toggle.update(selected: .control, colors: colors)
        #expect(updates == 2)
        toggle.update(selected: .control, colors: colors)
        #expect(updates == 2)

        // Theme color change invalidates once.
        colors.selectionFill = NSColor(srgbRed: 0.3, green: 0.4, blue: 0.5, alpha: 0.5)
        toggle.update(selected: .control, colors: colors)
        #expect(updates == 3)
        toggle.update(selected: .control, colors: colors)
        #expect(updates == 3)
    }
}
