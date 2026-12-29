import AppKit
@testable import CmuxNextRemoteView
import Testing

/// Verifies that ``RemoteHoverToolbar`` reuses cached Take Over and Hand Back button icons across repeated
/// state updates.
@MainActor @Suite struct RemoteHoverToolbarIconReuseTests {
    @Test func reusesTakeOverAndHandBackIconsAcrossStateUpdates() throws {
        let toolbar = RemoteHoverToolbar(frame: NSRect(x: 0, y: 0, width: 420, height: RemoteHoverToolbar.height))
        let settings = RemoteDesktopSettings()
        let colors = RemotePaneColors()
        var state = RemotePaneState(hostName: "mac-studio", requestedMode: .view)
        toolbar.update(state: state, settings: settings, colors: colors)
        let takeOverFirst = try #require(toolbar.takeOverButton.image)

        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(toolbar.takeOverButton.image === takeOverFirst)

        state.requestedMode = .control
        toolbar.update(state: state, settings: settings, colors: colors)
        let handBackFirst = try #require(toolbar.takeOverButton.image)
        #expect(handBackFirst !== takeOverFirst)

        state.requestedMode = .view
        toolbar.update(state: state, settings: settings, colors: colors)
        #expect(toolbar.takeOverButton.image === takeOverFirst)
    }
}
