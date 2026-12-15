import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import Foundation
import Testing

/// Temporary probe (verify branch only, never in a PR): why the tab menu has no Picture in Picture row.
@MainActor struct PiPProbeDebugTests {
    @Test func probe() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let tab = PictureInPictureTests.tab(), key = "video"
        services.cache.install(tab, for: key)
        defer { services.cache.browsers[key] = nil }
        tab.simulate(.mediaChanged(BrowserMediaState(title: "Clip", isPlaying: true, isVideo: true)))
        let id = PictureInPictureHandlers.actionID
        print("PIPPROBE media=\(String(describing: services.cache.existingBrowser(key)?.tab.state.media))")
        print("PIPPROBE entries=\(services.registry.contextMenuEntries(for: .tab))")
        let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: key))
        print("PIPPROBE hidden=\(ActionTargetVisibility.isHidden(id, invocation: invocation, in: services.registry)) available=\(services.registry.isAvailable(id))")
        let menu = services.registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: key), implied: .browserFocused)
        func dump(_ items: [NSMenuItem], _ depth: Int) {
            for item in items {
                print("PIPPROBE item \(String(repeating: "  ", count: depth))\(item.title) id=\(ActionRegistry.menuRun(of: item).map { "\($0.id)" } ?? "-")")
                if let sub = item.submenu { dump(sub.items, depth + 1) }
            }
        }
        dump(menu.items, 0)
    }
}
