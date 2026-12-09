import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextSidebar

/// The sidebar's space bar: the local daemon's profiles with their stored icons (`SidebarMapping.spaces`).
/// Window `window` never lists another window's incognito space (spaces-incognito-audit leak 9): a normal
/// window lists none, and so its sidebar snapshot records none. Nor does it list a space of another instance
/// (`SpaceInstances`: a window New Window opened lists only its own spaces, and no other window lists those).
@MainActor enum SidebarSpaceBar {
    static func profiles(_ local: DaemonService, window: String, windows: WindowManager) -> [SidebarProfile] {
        let incognito = windows.incognitoSpaceMarks.hidden(except: windows.incognitoSpaces[window])
        let instances = windows.spaceInstances.bySpace.isEmpty ? [] : windows.spaceInstances.hidden(local.store.profileIDs, for: windows.instance(ofWindow: window))
        return SidebarMapping.spaces(local.store, image: IconAssetImages.shared.sidebarIcon(owner: local),
                                     hiding: instances.isEmpty ? incognito : incognito.union(instances), attention: { windows.services.remoteSpaces.needsAttention($0) })
    }
}
