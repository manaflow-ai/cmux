#if os(iOS) && DEBUG
import CmuxTabsKit
import CoreGraphics
import Foundation

/// `-cmux-mobile-demo rapid-paging`: quick flicks between a workspace's tabs, each coming while the
/// last one's landing still runs (Aziz, 2026-12-19: "quick successive swipes interrupt the running
/// page transition and page immediately"). Four flicks on, four back, then three spaced out. The
/// flicks go through the handlers a finger drives (`TabsKitDemo.pageSwipe`), on the paged-strip
/// mock's workspace when the launch has it (`CMUX_MOBILE_MOCK_STRIP=1`), else the cmux workspace.
/// With `devswitch.tabs.interruptPaging` off, a flick that comes mid-landing is refused, as before.
extension DemoDriver {
    func rapidPaging() async {
        let store = shell.store
        let workspaceID = store.workspace(id: "ws-strip") != nil ? "ws-strip" : "ws-cmux"
        guard let workspace = store.workspace(id: workspaceID), let first = workspace.tabs.first else { return }
        store.requestOpen(tabID: first.id, in: workspaceID)
        shell.tab = .workspaces
        await pause(1.0)
        shell.workspacesPath = [workspace]
        await pause(2.5)
        // A flick: 230 points in 0.1 s (2,300 pt/s), the next 0.06 s after it lifts, well inside the
        // 0.4 s landing.
        for (dx, gap) in [(-230.0, 0.06), (-230, 0.06), (-230, 0.06), (-230, 1.6), (230, 0.06), (230, 0.06), (230, 0.06), (230, 1.6),
                          (-230, 0.9), (-230, 0.9), (230, 1.6)] {
            NotificationCenter.default.post(name: TabsKitDemo.pageSwipe, object: nil, userInfo: [
                TabsKitDemo.translationKey: CGFloat(dx), TabsKitDemo.durationKey: 0.1, TabsKitDemo.flingKey: true,
            ])
            await pause(0.1 + gap)
        }
    }
}
#endif
