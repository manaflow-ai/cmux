#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation

/// Programmatic routes into a workspace at the moments a person never picks, for
/// `WorkspacesNavBarAfterRouteUITests` (`-cmux-mobile-demo nav-route-*`). Each goes through the
/// production entry point a link, a notification or New Task uses (`open(target:)`,
/// `startedTask`), never a test-only path:
/// - `nav-route-stall`: on Home, the main thread busy 1.5 s, the route, then 1.5 s more: the tab
///   switch and the push land in one late update (Aziz's "the app hung for a bit, then it switched
///   to the Workspaces tab", 2026-12-04).
/// - `nav-route-mid-push`: a row's push of `ws-web` is still animating when the route to `ws-cmux` comes.
/// - `nav-route-mid-pop`: Back from `ws-web` is still animating when the route to `ws-cmux` comes.
/// - `nav-route-new-task`: New Task's one workspace (`startedTask`) opens from the Home tab.
/// - `nav-route-pop-mid-push`: a row's push of `ws-web` is cut short by code emptying the path
///   50 ms in (a team switch's `closeTeamScreens` while a page opens), then the route to `ws-cmux`.
/// - `nav-route-chief`: a Chief notification (`open(target: .chief)`) from the Workspaces tab: Home's
///   stack, never shown, gets Chief's conversation, which hides the bar.
extension DemoDriver {
    /// Launched by `-cmux-mobile-demo` (the UI tests) only: not in `names`.
    nonisolated static let navRouteNames: Set<String> = ["nav-route-stall", "nav-route-mid-push", "nav-route-mid-pop", "nav-route-new-task", "nav-route-chief", "nav-route-pop-mid-push"]

    func navRoute(_ name: String) async {
        let target = NotificationTarget.workspace(id: "ws-cmux", tabID: nil)
        switch name {
        case "nav-route-stall":
            shell.tab = .home
            await pause(1.0)
            navRouteLog("stall start")
            Self.holdMainThread(1.5)
            shell.open(target: target)
            Self.holdMainThread(1.5)
            navRouteLog("stall end")
        case "nav-route-mid-push":
            shell.tab = .workspaces
            await pause(1.0)
            guard let web = shell.store.workspace(id: "ws-web") else { return }
            shell.workspacesPath.append(web)
            await pause(0.12)
            navRouteLog("route while the push animates")
            shell.open(target: target)
        case "nav-route-mid-pop":
            shell.tab = .workspaces
            await pause(1.0)
            guard let web = shell.store.workspace(id: "ws-web") else { return }
            shell.workspacesPath.append(web)
            await pause(1.5)
            shell.workspacesPath.removeLast()
            await pause(0.1)
            navRouteLog("route while the pop animates")
            shell.open(target: target)
        case "nav-route-new-task":
            shell.tab = .home
            await pause(1.0)
            guard let ws = shell.store.workspace(id: "ws-cmux") else { return }
            shell.startedTask([ws])
        case "nav-route-pop-mid-push":
            shell.tab = .workspaces
            await pause(1.0)
            guard let web = shell.store.workspace(id: "ws-web") else { return }
            shell.workspacesPath.append(web)
            await pause(0.05)
            navRouteLog("path emptied while the push animates")
            shell.closeTeamScreens()
            await pause(1.0)
            shell.open(target: target)
        case "nav-route-chief":
            shell.tab = .workspaces
            await pause(1.0)
            shell.open(target: .chief(conversationID: nil))
        default:
            break
        }
        navRouteLog("\(name) done")
    }

    /// The main thread busy, as under a stall: no frame is drawn and nothing else runs meanwhile.
    private static func holdMainThread(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func navRouteLog(_ line: String) {
        print("demo step: \(line)")
    }
}
#endif
