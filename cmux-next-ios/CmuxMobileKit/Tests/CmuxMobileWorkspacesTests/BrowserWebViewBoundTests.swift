#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Each live `WKWebView` spawns its own `com.apple.WebKit.WebContent` process in the simulator.
/// Native and local browser tabs must keep live web views bounded, avoid eager creation for
/// unshown tabs, and drop closed/inactive models cleanly.
@MainActor @Suite(.serialized) struct BrowserWebViewBoundTests {
    private func defaults() -> UserDefaults {
        let name = "browser-webview-bound-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func nativeBrowserTabsCapsLiveModelsAndRestoresEvictedTab() throws {
        let native = NativeBrowserTabs(defaults: defaults())
        for i in 0..<24 {
            let url = try #require(URL(string: "https://example.com/page-\(i)"))
            native.open(tab: "t-\(i)", macID: "mac-a", at: url)
            #expect(native.liveModelCount <= NativeBrowserTabs.modelCap,
                    "live native models \(native.liveModelCount) exceeded cap \(NativeBrowserTabs.modelCap) at tab \(i)")
        }
        #expect(native.liveModelCount == NativeBrowserTabs.modelCap)
        // Every tab stays marked native and remembers its address even after eviction.
        for i in 0..<24 {
            #expect(native.isNative(tab: "t-\(i)", macID: "mac-a"))
        }
        let restored = try #require(native.model(tab: "t-0", macID: "mac-a"))
        #expect(restored.url?.absoluteString == "https://example.com/page-0")
        #expect(native.liveModelCount <= NativeBrowserTabs.modelCap)
    }

    @Test func closingAndRetainingNativeTabsDropsMirroredModels() throws {
        let native = NativeBrowserTabs(defaults: defaults())
        for i in 0..<12 {
            let url = try #require(URL(string: "https://example.com/mirror-\(i)"))
            native.open(tab: "m-\(i)", macID: "mac-a", at: url)
            _ = native.close(tab: "m-\(i)", macID: "mac-a")
            #expect(native.liveModelCount <= NativeBrowserTabs.pausedModelCap,
                    "paused models \(native.liveModelCount) exceeded paused cap \(NativeBrowserTabs.pausedModelCap)")
        }
        // Once the Mac no longer lists those tabs, mirrored-back models cannot linger.
        native.retain(tabs: [])
        #expect(native.liveModelCount == 0, "retain(tabs:) leaked \(native.liveModelCount) closed native browser models")
    }

    @Test func workspaceRefreshMakesNoWebViewsForUnshownNativeTabs() throws {
        let native = NativeBrowserTabs(defaults: defaults())
        native.preference = { .phone }
        native.seedWindow = .zero
        native.listed(macID: "mac-a", browserTabs: [])

        let tabs = try (0..<10).map { i in
            let url = try #require(URL(string: "https://example.org/doc-\(i)"))
            return WorkspaceTab(id: "b-\(i)", kind: .browser, title: "Doc \(i)", url: url)
        }
        let placed = native.listed(macID: "mac-a", browserTabs: tabs.map { ($0.id, $0.url) })
        #expect(placed.count == 10)
        #expect(native.liveModelCount == 0)

        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.workspaces = [Workspace(id: "ws-many", macID: "mac-a", title: "Many", directory: "~", tabs: tabs, lastActivityAt: Date())]
        let directory = StreamedBrowserDirectory()
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-many", native: native, streamed: directory)
        source.paneFilter = PaneFilterSetting(defaults: nil)
        source.paneFilter.showsBrowsers = true
        source.refreshTabs()

        #expect(source.tabs.count == 10)
        #expect(source.tabs.first?.subtitle == "example.org")
        #expect(native.liveModelCount == 0,
                "listing workspace tabs eagerly created \(native.liveModelCount) WKWebViews before any tab was shown")
    }

    @Test func localBrowsersInWorkspaceAreCappedAndPrunedOnRefresh() throws {
        let tabs = try (0..<20).map { i in
            let url = try #require(URL(string: "https://example.net/local-\(i)"))
            return WorkspaceTab(id: "loc-\(i)", kind: .browser, title: "Local \(i)", url: url)
        }
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.workspaces = [Workspace(id: "ws-local", macID: "mac-a", title: "Local", directory: "~", tabs: tabs, lastActivityAt: Date())]
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-local",
                                         native: NativeBrowserTabs(defaults: defaults()),
                                         streamed: StreamedBrowserDirectory())
        source.paneFilter = PaneFilterSetting(defaults: nil)
        source.paneFilter.showsBrowsers = true
        source.activate("loc-0")

        for tab in tabs {
            _ = source.localBrowser(tab)
            #expect(source.liveBrowserCount <= WorkspaceTabsSource.browserModelCap,
                    "local browsers \(source.liveBrowserCount) exceeded cap \(WorkspaceTabsSource.browserModelCap)")
        }
        #expect(source.existingBrowser("loc-0") != nil, "the active tab must not be evicted")

        store.workspaces = [Workspace(id: "ws-local", macID: "mac-a", title: "Local", directory: "~", tabs: [tabs[0]], lastActivityAt: Date())]
        source.refreshTabs()
        #expect(source.liveBrowserCount == 1, "removed tabs were not pruned from local browsers (\(source.liveBrowserCount) left)")
    }

    @Test func memoryWarningTrimsInactiveBrowserModels() throws {
        let native = NativeBrowserTabs(defaults: defaults())
        for i in 0..<6 {
            let url = try #require(URL(string: "https://example.com/mem-\(i)"))
            native.open(tab: "mem-\(i)", macID: "mac-a", at: url)
        }
        #expect(native.liveModelCount == 6)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(native.liveModelCount == 0, "memory warning did not release \(native.liveModelCount) off-screen native browser models")
        #expect(native.isNative(tab: "mem-0", macID: "mac-a"))
        #expect(native.model(tab: "mem-0", macID: "mac-a")?.url?.absoluteString == "https://example.com/mem-0")
    }
}
#endif
