import AppKit
@testable import CmuxNextApps
import CmuxNextPages
import Foundation
import Testing

@MainActor
@Suite
struct AppStoreNativeViewCacheTests {
    private final class StubOps: AppStoreOps {
        func read(_ op: String, args: AppJSON) async throws(AppsClientError) -> AppJSON { .object([:]) }
        func change(_ kind: AppStoreChangeKind, app: String) async -> AppsStoreChange.Outcome { .done }
        func setHidden(_ app: String, hidden: Bool) async throws(AppsClientError) {}
        func open(_ app: String) {}
        func openLink(_ url: URL) {}
        func observeChanges(owner: AnyObject, _ onChange: @escaping @MainActor () -> Void) {}
    }

    @Test func rebuildSkipsTabBarTeardownWhenSelectionIsUnchanged() {
        let view = AppStoreNativeView(ops: StubOps())
        #expect(view.tabBarBuildCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        view.layoutSubtreeIfNeeded()
        #expect(view.tabBarBuildCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 820, height: 480)
        view.layoutSubtreeIfNeeded()
        #expect(view.tabBarBuildCount == 1)

        view.show(appID: nil, tab: .installed)
        view.layoutSubtreeIfNeeded()
        #expect(view.tabBarBuildCount == 2)

        view.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        view.layoutSubtreeIfNeeded()
        #expect(view.tabBarBuildCount == 2)
    }
}
