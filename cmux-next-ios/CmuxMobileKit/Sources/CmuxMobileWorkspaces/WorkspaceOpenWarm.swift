#if os(iOS)
import CmuxMobileAgentChat
import CmuxTabsKit
import SwiftUI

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
}
#endif
