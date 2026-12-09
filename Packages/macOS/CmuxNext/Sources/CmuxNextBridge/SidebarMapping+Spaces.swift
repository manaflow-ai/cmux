public import CmuxNextDaemon
public import CmuxNextSidebar
import CmuxNextDesign

extension SidebarMapping {
    /// The sidebar's space bar: `store`'s profiles in order (empty when it has none; the bar hides
    /// below two), each with its stored image or SVG icon once `image` has read it (cx-qno.2.2). Spaces in
    /// `hiding` (incognito spaces in a normal window) are left out. `computer`: a space's computer when it is not this Mac.
    /// `attention` marks a space whose computer needs the person; a space with no icon of its own shows its computer's kind.
    public static func spaces(_ store: DaemonStore, image: (String) -> SidebarFavicon?, hiding: Set<String> = [],
                              computer: (String) -> MachineID? = { _ in nil },
                              attention: (ProfileID) -> Bool = { _ in false }) -> [SidebarProfile] {
        store.profiles.filter { !hiding.contains($0.id.rawValue) }.sorted { $0.index < $1.index }.map { profile in
            SidebarProfile(id: SidebarProfileKey(profile.id.rawValue), name: profile.name, color: profile.color.flatMap(GroupColor.init(rawValue:)),
                           icon: profile.icon ?? (profile.defaultSessionID.map { !$0.isEmpty && $0 != store.registryID } == true ? "desktopcomputer" : nil),
                           image: profile.icon.flatMap(image), computer: computer(profile.id.rawValue),
                           needsAttention: attention(profile.id))
        }
    }
}
