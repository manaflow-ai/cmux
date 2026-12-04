import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextSidebar

/// The sidebar's space bar: window `window`'s own spaces (`WindowManager.spaces(of:)`) with their stored icons
/// (`SidebarMapping.spaces`), never another window's incognito space (spaces-incognito-audit leak 9).
@MainActor enum SidebarSpaceBar {
    static func profiles(_ local: DaemonService, window: String, windows: WindowManager) -> [SidebarProfile] {
        SidebarMapping.spaces(local.store, image: IconAssetImages.shared.sidebarIcon(owner: local), only: windows.states[window].map(windows.spaces(of:)),
                              hiding: windows.incognitoSpaceMarks.hidden(except: windows.incognitoSpaces[window]))
    }
}
