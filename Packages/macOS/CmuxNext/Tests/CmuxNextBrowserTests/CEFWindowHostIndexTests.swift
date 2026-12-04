import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Perf wave 2 (WP9): a Chromium tab event found its pane by asking every host of the session `owns(window:)`, and a
/// host whose own window was another one read the window of each of its tabs through the shim (`cmux_tab_window_id`).
/// An extension action change comes on every tab switch: in a session of many Chromium panes (each agent chat page is
/// one) the walk was most of a browser switch's main-thread time (311 samples of `forkTabEvent`, 267 of them in
/// `owns`). The runtime keeps which hosts can own each window (`CEFWindowHosts`), changed when a window or a tab comes or
/// goes, so one event costs the same in a session of 6 panes and of 60.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFWindowHostIndexTests {
    /// `count` panes, each showing one Chromium page in its own live window: pane `i` has window `1 + i` and browser
    /// `100 + i`.
    static func session(panes count: Int) throws -> (runtime: CEFRuntime, tabs: [CEFTab], root: URL) {
        WindowSpyShim.reset()
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-window-hosts-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try WindowSpyShim.library(), storage: CEFProfileStorage(root: root))
        // Outlives the test: a shown tab schedules work that reads its runtime after the test returned.
        _ = Unmanaged.passRetained(runtime)
        var tabs: [CEFTab] = []
        for index in 0..<Int32(count) {
            let key = CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default)
            let host = CEFPaneHost(key: key, runtime: runtime)
            runtime.hosts[key] = host
            host.endOfTurn = { $0() }
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.present(tab, in: container)
            host.createDeferred()
            let browser = 100 + index
            WindowSpyShim.windows[browser] = 1 + index
            runtime.handle(.afterCreated(browser: browser, request: try #require(runtime.pendingWindows.keys.first), window: 1 + index))
            #expect(host.window == .live(window: 1 + index), "pane \(index) has its own window")
            tabs.append(tab)
        }
        WindowSpyShim.windowReads = 0
        WindowSpyShim.actionReads = []
        return (runtime, tabs, root)
    }

    /// One extension action change in pane 3's window: pane 3's shown page reads its actions, and each lookup asks one
    /// host and no tab's window through the shim, in a session of 6 panes and in one of 60.
    @Test(arguments: [6, 60])
    func anExtensionActionChangeReachesItsPaneWithoutAWalkOfTheSession(panes: Int) throws {
        let session = try Self.session(panes: panes)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let target = session.tabs[3]
        let browser = try #require(target.browserID)
        let checksBefore = session.runtime.windowHosts.checks

        session.runtime.handle(.tab(.extensionActionsChanged, browser: browser, window: 4, value: 0))

        #expect(WindowSpyShim.actionReads == [browser], "pane 3's page reads its actions, no other page does")
        #expect(WindowSpyShim.windowReads == 0, "the lookup read \(WindowSpyShim.windowReads) tab windows through the shim")
        // Two lookups (the pages' actions, the profile's extension store), each asking the window's own host only.
        #expect(session.runtime.windowHosts.checks - checksBefore == 2, "the lookups asked more hosts than the window's own")
    }

    /// A tab Chromium inserted into another pane's window (an extension moved it) counts for its own pane too, as the
    /// walk's per-tab window read found it: the change in that window reaches both panes' pages.
    @Test func aTabInsertedIntoAnotherPanesWindowCountsForItsOwnPane() throws {
        let session = try Self.session(panes: 6)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let moved = session.tabs[5]
        let browser = try #require(moved.browserID)
        WindowSpyShim.windows[browser] = 3
        session.runtime.handle(.tab(.removed, browser: browser, window: 6, value: 0))
        session.runtime.handle(.tab(.inserted, browser: browser, window: 3, value: 0))
        WindowSpyShim.actionReads = []

        session.runtime.handle(.tab(.extensionActionsChanged, browser: 102, window: 3, value: 0))

        #expect(Set(WindowSpyShim.actionReads) == [102, browser], "both panes with a tab in window 3 read: \(WindowSpyShim.actionReads)")
    }
}

/// Stand-in shim functions: `cmux_shim_create_window` reports the browser started; `cmux_shim_tab_window_id` answers
/// the window the test put a browser in and counts its calls; `cmux_shim_ext_actions` records the browser whose
/// actions it was asked for; `cmux_shim_fork_api_version` reports 27; every other function does nothing and returns 0.
private nonisolated enum WindowSpyShim {
    nonisolated(unsafe) static var windows: [Int32: Int32] = [:]
    nonisolated(unsafe) static var windowReads = 0
    nonisolated(unsafe) static var actionReads: [Int32] = []

    static func reset() {
        windows = [:]
        windowReads = 0
        actionReads = []
    }

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let tabWindowID: @convention(c) (Int32) -> Int32 = { browser in
            WindowSpyShim.windowReads += 1
            return WindowSpyShim.windows[browser] ?? 0
        }
        let extActions: @convention(c) (Int32, Int32) -> UnsafeMutablePointer<CChar>? = { browser, _ in
            WindowSpyShim.actionReads.append(browser)
            return nil
        }
        let forkAPIVersion: @convention(c) () -> Int32 = { 27 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_window_id": unsafeBitCast(tabWindowID, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_ext_actions": unsafeBitCast(extActions, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_fork_api_version": unsafeBitCast(forkAPIVersion, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
