import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteHoverToolbarCacheTests {
    @Test func cachesUpdateAndStopSpacingAcrossRepeatedIdenticalPasses() {
        _ = NSApplication.shared
        let toolbar = RemoteHoverToolbar(frame: NSRect(x: 0, y: 0, width: 420, height: RemoteHoverToolbar.height))
        var updates = 0
        var stopSpacings = 0
        toolbar.onApplyUpdate = { updates += 1 }
        toolbar.onApplyStopSpacing = { stopSpacings += 1 }

        let settings = RemoteDesktopSettings()
        var colors = RemotePaneColors()
        var state = RemotePaneState(hostName: "mac-studio", requestedMode: .view)

        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(updates == 1)
        #expect(stopSpacings == 1)

        // Identical update skips both full toolbar update and stop spacing walk.
        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(updates == 1)
        #expect(stopSpacings == 1)

        // Changing hostName runs update once, but skips stop spacing walk since visibility is unchanged.
        state.hostName = "mac-mini"
        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(updates == 2)
        #expect(stopSpacings == 1)

        // Changing colors invalidates update cache once.
        colors.textPrimary = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(updates == 3)
        #expect(stopSpacings == 1)

        // Toggling leavesStopApart invalidates both update and stop spacing caches.
        toolbar.leavesStopApart = true
        #expect(stopSpacings == 2)
        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(updates == 4)
        #expect(stopSpacings == 2)
    }
}
