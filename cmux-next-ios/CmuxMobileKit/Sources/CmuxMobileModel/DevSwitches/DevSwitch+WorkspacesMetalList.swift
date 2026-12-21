import Foundation

extension DevSwitch {
    /// The Workspaces list drawn by the shared Metal list renderer (`CmuxMetalList`, a prototype) in place of the
    /// UICollectionView, from the same store, grouping and list model. `CMUX_METAL_LIST=1` at launch turns it on too.
    /// Read when the list mounts (switching it remounts the list).
    public static let workspacesMetalList = DevSwitch("workspaces.metal", title: "Workspaces Metal List", default: "off", [
        "off": "Off (UICollectionView list)", "on": "On (Metal prototype)",
    ])
}
