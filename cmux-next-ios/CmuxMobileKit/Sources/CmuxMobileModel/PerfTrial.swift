import Foundation

/// A change on trial against the code it replaces, both in one DEBUG build: launched with
/// `-cmuxMobile.perfTrial.NAME off`, the app runs the code from before the change, so a bench
/// can run the two in turn on one binary and one simulator. A release build has no such switch:
/// it always runs the new code. A trial that is kept loses its entry here; one that is not is
/// reverted with it.
public enum PerfTrial {
    /// A row whose place in its Mac's order alone changed keeps its cell as it is
    /// (`WorkspacesListItem.looksLike`), instead of being drawn again.
    public static let rowLook = isOn("rowLook")
    /// A whole inbox build copies no run of rows a row at a time (`RecentSection.runs`), and the
    /// inbox it replaces is freed off the main thread (`WorkspaceInbox.Memo`).
    public static let inboxBuild = isOn("inboxBuild")
    /// A whole inbox build hashes each row's id three times instead of nine and copies no row to
    /// read its id (`WorkspaceInbox.init`, `WorkspaceInbox.Memo.inbox`).
    public static let inboxLean = isOn("inboxLean")
    /// The store's id map is built again from each row's id where the row is, one write a row,
    /// instead of from a copy of every row (`AppStore.index(ofWorkspace:macID:)`).
    public static let storeIndex = isOn("storeIndex")

    private static func isOn(_ name: String) -> Bool {
        #if DEBUG
        UserDefaults.standard.string(forKey: "cmuxMobile.perfTrial.\(name)") != "off"
        #else
        true
        #endif
    }
}
