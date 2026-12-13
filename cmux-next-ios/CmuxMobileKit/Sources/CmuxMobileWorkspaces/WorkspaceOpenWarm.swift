#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxTabsKit
import SwiftUI
import UIKit

/// The workspace page's view types for the chat open warm-up (`ChatOpenWarmUp.start(more:)`,
/// `devswitch.chat.openWarm`): the screen a workspace row's tap pushes, its tabs, a tab's page,
/// the composer's accessory and a tab's card. Made off the main thread; nothing of a view runs.
public enum WorkspaceOpenWarm {
    public static func types() -> Int {
        var made = 0
        made += ChatOpenWarmUp.touch(WorkspaceScreen.self)
        made += ChatOpenWarmUp.touch(TabsView<WorkspaceTabsSource>.self)
        made += ChatOpenWarmUp.touch(WorkspaceTabPage.self)
        made += ChatOpenWarmUp.touch(WorkspaceTabAccessory.self)
        made += ChatOpenWarmUp.touch(WorkspaceTabCard.self)
        return made
    }

    /// `devswitch.chat.openWarm` `screen`: a workspace screen in a navigation stack, for the warm-up
    /// to lay out off screen once (`ChatOpenWarmUp.start(screen:)`). It stands on a store and a
    /// chat directory of its own, with one workspace of two agent chats on no Mac: nothing of the
    /// person's workspaces, chats, Macs or tab memory is read, written or dialled, it claims no
    /// terminal's size, and it counts as nobody's use of a chat (no usage counter, and no launch
    /// mark for its composer: a chat face out of sight, `chatFaceHidden`).
    @MainActor
    public static func screen() -> UIViewController {
        let id = "open-warm-up"
        let workspace = Workspace(
            id: id, macID: "\(id)-mac", title: "Workspace", directory: "~",
            tabs: [WorkspaceTab(id: "\(id)-a", kind: .agent, title: "Agent", subtitle: "", harness: "claude"),
                   WorkspaceTab(id: "\(id)-b", kind: .agent, title: "Agent", subtitle: "", harness: "codex")],
            lastActivityAt: Date(), activeTabID: "\(id)-a")
        let team = Team(id: "\(id)-team", name: "", macs: [MacDevice(id: "\(id)-mac", name: "Mac", isOnline: false)])
        let store = AppStore(teams: [team], activeTeamID: team.id, workspaces: [workspace], feed: [], tabMemory: .inMemory())
        return UIHostingController(rootView: NavigationStack {
            WorkspaceScreen(store: store, workspaceID: id, warmUp: true)
        }.environment(store).environment(\.chatFaceHidden, true))
    }
}
#endif
