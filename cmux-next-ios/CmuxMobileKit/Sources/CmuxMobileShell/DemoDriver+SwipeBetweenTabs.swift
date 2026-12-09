#if os(iOS) && DEBUG
import CmuxTabsKit
import CoreGraphics
import Foundation

/// `-cmux-mobile-demo swipe-between-tabs` (the What's New clip): the cmux workspace on its Claude
/// chat, then sideways swipes on the page (`TabsKitDemo.pageSwipe`, the handlers a finger drives):
/// on to the terminal and the web page, a short swipe that springs back, and back to the chat.
/// The web page is `CMUX_MOBILE_DEMO_BROWSER_URL`, else a page drawn here (no network). Run by the
/// launch argument only (the clip's), so it stays out of `DemoDriver.names` (the Developer page's list).
extension DemoDriver {
    func swipeBetweenTabs() async {
        let store = shell.store
        if let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }),
           let t = store.workspaces[w].tabs.firstIndex(where: { $0.id == "t-docs" }) {
            let env = ProcessInfo.processInfo.environment
            store.workspaces[w].tabs[t].url = env["CMUX_MOBILE_DEMO_BROWSER_URL"].flatMap { URL(string: $0) } ?? Self.swipeDemoPage
        }
        store.requestOpen(tabID: "t-claude", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        await pause(2.0)
        let width: CGFloat = 300
        for dx in [-width, -width, -90, width, width] {
            NotificationCenter.default.post(name: TabsKitDemo.pageSwipe, object: nil,
                                            userInfo: [TabsKitDemo.translationKey: dx, TabsKitDemo.durationKey: 0.42])
            await pause(1.4)
        }
    }

    /// A small page for the web tab, light and dark, drawn without the network.
    static let swipeDemoPage: URL? = {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>Swift docs</title>\
        <style>body{font:18px -apple-system;padding:120px 24px 0;margin:0;color:#111}h1{font-size:30px}\
        p{color:#555;line-height:1.45}@media (prefers-color-scheme: dark){body{background:#000;color:#fff}p{color:#aaa}}</style>\
        </head><body><h1>Swift docs</h1><p>Concurrency, actors and tasks.</p><p>Swipe sideways to move between tabs.</p></body></html>
        """
        return URL(string: "data:text/html;charset=utf-8,\(html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")")
    }()
}
#endif
