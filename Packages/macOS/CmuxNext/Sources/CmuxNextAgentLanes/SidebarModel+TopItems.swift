import CmuxNextCompat
import CmuxNextDesign
import CmuxNextHomeEngine
public import CmuxNextSidebar
import Observation

/// The client-only items at the very top of a window's sidebar: the Channels entry after Home
/// while `home.channelsEnabled` is on (cx-frn2y), and the Chief's subagent rows under the Chief
/// item (`ChiefSidebar`), which draw only once the person adds that item. No Lanes item (Lawrence
/// 2026-10-20). What's New never shows here: after an update it is only the bottom-left "cmux
/// Updated!" card (Lawrence 2026-10-18). Agent chats on other machines never show here either: the
/// top band holds Home and what the person put there (Lawrence 2026-10-26); those chats are in the
/// Priority view and Home. A look's nav block (`sidebar.nav`) draws first, above Home (`SidebarTransientItem.nav`).
extension SidebarModel {
    /// Keeps `transientTopItems` current until cancelled. `document`: the app's own sidebar document, which every
    /// window of that app draws from.
    public func followTopItems(chief: ChiefSidebar = .shared,
                               document: @escaping @MainActor @Sendable () -> SidebarDocStore?,
                               additional: @escaping @MainActor @Sendable () -> [SidebarTransientItem] = { [] },
                               newChatTrio: @escaping @MainActor @Sendable () -> [String]? = { nil }) -> Task<Void, Never> {
        let (initial, later) = ObservationStream.current { [weak self] in
            // Placed in a band, or anywhere in the sidebar document (a group or a machine list): never this window's
            // rows, which its workspace membership filters, so every window's feed tells the same. Each is a keyed
            // read (`layoutRefs`, `placesItem`): a workspace made, closed or moved wakes none of them.
            (Self.topItems(chief: chief, newChatTrio: newChatTrio()) + additional(), self.map { $0.layoutRefs.places(.builtIn(.chief)) } == true
                || document()?.placesItem(with: .builtIn(.chief)) == true,
             self.map { model in SidebarTransientItem.chiefAnchors.contains { model.layoutRefs.places($0) } } == true)
        }
        if transientTopItems != initial.0 { transientTopItems = initial.0 }
        if chief.isPlaced != initial.1 { chief.isPlaced = initial.1 }
        if chief.showsThread != initial.2 { chief.showsThread = initial.2 }
        // task-owner: the bridge (cancelled in teardown); event-driven (Observation)
        return Task { [weak self] in
            for await items in later {
                guard let self else { return }
                if transientTopItems != items.0 { transientTopItems = items.0 }
                if chief.isPlaced != items.1 { chief.isPlaced = items.1 }
                if chief.showsThread != items.2 { chief.showsThread = items.2 }
            }
        }
    }

    /// The items the feed shows now. Read inside an observation scope, so a change re-yields.
    /// The Chief is one line (Lawrence 2026-11-26: "ideally Chief is just a single line"): its subagents
    /// never draw as rows under it; the Chief pane's Subagents menu (`ChiefSidebar.allSubagents`) lists them.
    /// `newChatTrio`: New Agent Chat's agents (`AgentTrio`), for a nav row that runs it.
    public static func topItems(chief: ChiefSidebar = .shared, newChatTrio: [String]? = nil) -> [SidebarTransientItem] {
        SidebarTransientItem.nav(DesignSettings.shared.sidebarSections.nav, newChatTrio: newChatTrio)
            + [DesignSettings.shared.homeChannelsEnabled && !HomeDock.classic ? SidebarTransientItem.channels : nil].compactMap(\.self)
    }
}
