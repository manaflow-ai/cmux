#if os(iOS) && DEBUG
import CmuxMobileWorkspaces
import CmuxTabsKit
import Foundation

/// `-cmux-mobile-demo tab-chip-menu`: the cmux workspace's web page, then its agent tab, each with
/// its tab's menu opened from its title at the top, as a tap on the active chip opens it (the What's
/// New clip `release-notes/next/clips/2026-12-04-iphone-tab-chip-menu.json`). The menus open
/// through the chip's own anchor (`TabsKitDemo.tabMenu`); the pauses pace the recording.
extension DemoDriver {
    func tabChipMenu() async {
        shell.store.requestOpen(tabID: "t-docs", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [ws]
        await pause(2.0)
        tabMenu(open: true)
        await pause(2.4)
        tabMenu(open: false)
        await pause(0.6)
        WorkspaceDemoDirector.shared.post(.activate("t-claude"))
        await pause(1.0)
        tabMenu(open: true)
        await pause(2.4)
        tabMenu(open: false)
    }

    private func tabMenu(open: Bool) {
        NotificationCenter.default.post(name: TabsKitDemo.tabMenu, object: nil, userInfo: [TabsKitDemo.openKey: open])
    }
}
#endif
