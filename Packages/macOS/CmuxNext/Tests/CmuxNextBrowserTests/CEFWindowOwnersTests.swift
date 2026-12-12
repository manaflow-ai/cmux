import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// 2026-12-06, a NIGHTLY with 1,266 workspaces: new tab, split and close tab lagged. A symbolicated sample of the main
/// thread put 8 to 12% of it in `CEFPaneHost.owns(window:)`: each Chromium tab event that names a window (an
/// extension's actions changed, its side panel, the extensions) asked every pane host of the app whether it owns that
/// window, and a host that did not own it by the window it recorded asked Chromium for the window of each of its tabs
/// (`cmux_shim_tab_window_id`). One event cost every pane's tabs. The owners of one window are now found from that
/// window's own hosts and tabs (`CEFWindowOwners`).
///
/// These tests drive the runtime through the shim's event callback (`CEFRuntime.handle`) over a stand-in shim that
/// keeps Chromium's windows and sends the fork's tab strip events as the fork does, and read what the runtime asks
/// the shim: how often it reads a tab's window, and whose extension icons it reads (only a window's owners read
/// theirs, the shown tab at once). The cost of one event must not depend on how many panes exist, and the owners of a
/// window must be the same hosts as before: window 0 names no host; a host owns the window it recorded when its
/// window came up, and every window Chromium has one of its tabs in (a tab that waits to move does not count).
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFWindowOwnersTests {
    /// A pane host and the browsers of its tabs, the first shown when the pane was made with `shown`.
    struct Pane {
        let host: CEFPaneHost
        let tabs: [CEFTab]
        /// The view the shown tab is presented in, kept for the test.
        let container: NSView
        var browsers: [Int32] { tabs.compactMap(\.browserID) }
    }

    static func runtime() throws -> (CEFRuntime, URL) {
        WindowsShim.record = WindowsShim.Record()
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-window-owners-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try WindowsShim.library(), storage: CEFProfileStorage(root: root))
        // Outlives the test: a shown tab schedules work that reads its runtime after the test returned.
        _ = Unmanaged.passRetained(runtime)
        WindowsShim.record.runtime = runtime
        return (runtime, root)
    }

    /// A pane whose Chromium window `window` holds `tabs` tabs. `recordsAtCreation` false: the window's id read 0 at
    /// its first browser's OnAfterCreated (the tab was not in the window's tab strip yet), so the pane owns its window
    /// only through its tabs. Then Chromium inserts the first browser, and each tab joins with `cmux_shim_tab_add`.
    static func pane(_ runtime: CEFRuntime, window: Int32, tabs count: Int, recordsAtCreation: Bool, shown: Bool) throws -> Pane {
        let host = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default))
        host.endOfTurn = { $0() }
        let first = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(first)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        if shown {
            host.present(first, in: container)
            host.createDeferred()
        } else {
            host.ensureCreated(first)
        }
        let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
        let browser = WindowsShim.record.nextBrowser
        WindowsShim.record.nextBrowser += 1
        if recordsAtCreation { WindowsShim.record.windows[browser] = window }
        runtime.handle(.afterCreated(browser: browser, request: request, window: recordsAtCreation ? window : 0))
        WindowsShim.record.windows[browser] = window
        runtime.handle(.tab(.inserted, browser: browser, window: window, value: 0))
        var tabs = [first]
        for _ in 1..<max(count, 1) {
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.ensureCreated(tab)
            tabs.append(tab)
        }
        #expect(tabs.allSatisfy { $0.browserID != nil }, "every tab has its browser")
        return Pane(host: host, tabs: tabs, container: container)
    }

    /// Chromium moves `browser` into `window` (an extension's chrome.tabs.move, the fork's own window guard): the fork
    /// reports it leaving its window's tab strip, then, when `window` sends tab events, joining that one.
    static func chromiumMoves(_ runtime: CEFRuntime, _ browser: Int32, to window: Int32, windowSendsEvents: Bool = true) {
        let from = WindowsShim.record.windows[browser] ?? 0
        WindowsShim.record.windows[browser] = window
        runtime.handle(.tab(.removed, browser: browser, window: from, value: 0))
        if windowSendsEvents { runtime.handle(.tab(.inserted, browser: browser, window: window, value: 0)) }
    }

    /// The `cmux_shim_tab_window_id` reads of each window event on the first pane's window, with `panes` panes.
    static func windowReadsPerEvent(panes: Int) throws -> [Int] {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        // The measured pane is the costly kind: its window id read 0 at creation, so only its tabs place it.
        let measured = try Self.pane(runtime, window: 1, tabs: 2, recordsAtCreation: false, shown: true)
        for index in 1..<panes {
            _ = try Self.pane(runtime, window: Int32(1 + index), tabs: 2, recordsAtCreation: index.isMultiple(of: 2), shown: false)
        }
        #expect(runtime.hosts.count == panes)
        let browser = try #require(measured.browsers.first)
        var reads: [Int] = []
        for kind in [CEFForkTabEvent.extensionActionsChanged, .sidePanelChanged, .extensionsChanged] {
            WindowsShim.record.windowReads = 0
            WindowsShim.record.iconReads = []
            runtime.handle(.tab(kind, browser: browser, window: 1, value: 0))
            reads.append(WindowsShim.record.windowReads)
            if kind == .extensionActionsChanged {
                #expect(WindowsShim.record.iconReads == [browser], "the window's owner got the event: its shown tab read its icons")
            }
        }
        return reads
    }

    /// The guard: one event on one window reads as many tab windows with 1,000 panes as with 10 (before, the 1,000
    /// panes read about 2,000 per event).
    @Test func oneWindowsEventReadsTheSameTabWindowsWithTenAndAThousandPanes() throws {
        let ten = try Self.windowReadsPerEvent(panes: 10)
        let thousand = try Self.windowReadsPerEvent(panes: 1000)
        #expect(ten == thousand, "tab window reads per event (actions, side panel, extensions): 10 panes \(ten), 1,000 panes \(thousand)")
        #expect(thousand.allSatisfy { $0 <= 2 }, "at most the window's own tabs are read: \(thousand)")
    }

    /// A tab Chromium moved into another pane's window makes its pane an owner of that window too, and of a window
    /// that sends no tab events (one Chromium made outside cmux); the pane keeps the window it recorded.
    @Test func aTabChromiumMovedMakesItsPaneAnOwnerOfItsNewWindow() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try Self.pane(runtime, window: 1, tabs: 2, recordsAtCreation: true, shown: true)
        let b = try Self.pane(runtime, window: 2, tabs: 1, recordsAtCreation: false, shown: true)
        let (a0, a1, b0) = (a.browsers[0], a.browsers[1], b.browsers[0])

        Self.chromiumMoves(runtime, a0, to: 2)
        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: b0, window: 2, value: 0))
        #expect(WindowsShim.record.iconReads.sorted() == [a0, b0].sorted(), "both panes own window 2: each shown tab reads")

        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: a1, window: 1, value: 0))
        #expect(WindowsShim.record.iconReads == [a0], "pane A still owns the window it recorded; pane B does not")

        Self.chromiumMoves(runtime, a1, to: 9, windowSendsEvents: false)
        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: a1, window: 9, value: 0))
        #expect(WindowsShim.record.iconReads == [a0], "pane A owns window 9 through its tab there; pane B does not")

        let tracked = runtime.windowOwners.trackedBrowserCount
        runtime.handle(.beforeClose(browser: a1))
        #expect(runtime.windowOwners.trackedBrowserCount == tracked - 1, "the closed browser left the index")
        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: a0, window: 9, value: 0))
        #expect(WindowsShim.record.iconReads.isEmpty, "the tab in window 9 closed: no pane owns it")
    }

    /// Chromium destroyed a window whose tab it sent no `removed` event for, and the tab is now in a window that sends
    /// no tab events: its pane owns that window.
    @Test func aTabOfADestroyedWindowMakesItsPaneAnOwnerWhereverChromiumPutsIt() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try Self.pane(runtime, window: 3, tabs: 1, recordsAtCreation: false, shown: true)
        let b = try Self.pane(runtime, window: 4, tabs: 1, recordsAtCreation: true, shown: true)
        let a0 = a.browsers[0]

        WindowsShim.record.windows[a0] = 8
        runtime.handle(.tab(.windowDestroyed, browser: 0, window: 3, value: 0))
        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: a0, window: 8, value: 0))
        #expect(WindowsShim.record.iconReads == [a0], "pane A owns window 8 through its tab there")
        #expect(!WindowsShim.record.iconReads.contains(b.browsers[0]))
    }

    /// A pane whose window is still being made owns no window; its window's id read 0 at creation, and window 0 names
    /// no pane; once Chromium inserted its tab, the pane owns that window.
    @Test func aPaneWhoseWindowIsBeingMadeOwnsItOnceChromiumPlacedItsTab() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try Self.pane(runtime, window: 6, tabs: 1, recordsAtCreation: true, shown: true)
        let host = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default))
        host.endOfTurn = { $0() }
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(tab)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.present(tab, in: container)
        host.createDeferred()
        #expect(host.isCreatingWindow)

        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: 0, window: 5, value: 0))
        #expect(WindowsShim.record.iconReads.isEmpty, "no pane owns window 5 yet")

        let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
        runtime.handle(.afterCreated(browser: 50, request: request, window: 0))
        #expect(host.window == .live(window: 0), "its window's id read 0 at creation")
        WindowsShim.record.iconReads = []
        WindowsShim.record.windowReads = 0
        runtime.handle(.tab(.extensionActionsChanged, browser: 50, window: 0, value: 0))
        runtime.handle(.tab(.sidePanelChanged, browser: 50, window: 0, value: 0))
        #expect(WindowsShim.record.iconReads.isEmpty && WindowsShim.record.windowReads == 0, "window 0 names no pane")

        WindowsShim.record.windows[50] = 5
        runtime.handle(.tab(.inserted, browser: 50, window: 5, value: 0))
        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: 50, window: 5, value: 0))
        #expect(WindowsShim.record.iconReads == [50], "the pane owns window 5 through its tab")
        #expect(!WindowsShim.record.iconReads.contains(other.browsers[0]))
        withExtendedLifetime(container) {}
    }

    /// A tab that waits to move into its own host's window (an agent's background tab, lent from its pane) does not
    /// make its new host an owner of the window it is still in.
    @Test func aTabThatWaitsToMoveMakesItsHostNoOwner() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = try Self.pane(runtime, window: 1, tabs: 2, recordsAtCreation: true, shown: true)
        let (shown, background) = (pane.tabs[0], pane.tabs[1])
        let shownBrowser = try #require(shown.browserID)
        background.readExtensionsForCommand() // Reads the icons its insertion left to read.
        pane.host.lendToAgent(background)
        #expect(background.awaitsWindowMove && background.host !== pane.host)

        WindowsShim.record.iconReads = []
        runtime.handle(.tab(.extensionActionsChanged, browser: shownBrowser, window: 1, value: 0))
        background.readExtensionsForCommand()
        #expect(WindowsShim.record.iconReads == [shownBrowser], "the waiting tab's host got no event for window 1")
    }
}

/// Stand-in shim functions that keep Chromium's side as the fork does: `cmux_shim_tab_window_id` reads `windows` and
/// counts each read; `cmux_shim_tab_add` gives the next browser in its anchor's window, then runs its OnAfterCreated and
/// the fork's `inserted` event before it returns; `cmux_shim_ext_actions` records whose icons were read;
/// `cmux_shim_create_window` reports the window started; `cmux_shim_fork_api_version` is 27; every other function does
/// nothing and returns 0.
private nonisolated enum WindowsShim {
    nonisolated struct Record {
        var windows: [Int32: Int32] = [:]
        var windowReads = 0
        var iconReads: [Int32] = []
        var nextBrowser: Int32 = 100
        weak var runtime: CEFRuntime?
    }

    // crash-allow: only the main thread touches it: the suite is serialized on the main actor and the runtime calls the shim from the main actor
    nonisolated(unsafe) static var record = Record()

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { anchor, _, _, _ in
            let browser = WindowsShim.record.nextBrowser
            WindowsShim.record.nextBrowser += 1
            let window = WindowsShim.record.windows[anchor] ?? 0
            WindowsShim.record.windows[browser] = window
            // main-proof: the runtime calls cmux_shim_tab_add on the main thread
            MainActor.assumeIsolated {
                WindowsShim.record.runtime?.handle(.afterCreated(browser: browser, request: 0, window: window))
                WindowsShim.record.runtime?.handle(.tab(.inserted, browser: browser, window: window, value: 0))
            }
            return browser
        }
        let tabWindowID: @convention(c) (Int32) -> Int32 = { browser in
            WindowsShim.record.windowReads += 1
            return WindowsShim.record.windows[browser] ?? 0
        }
        let extActions: @convention(c) (Int32, Int32) -> UnsafeMutablePointer<CChar>? = { browser, _ in
            WindowsShim.record.iconReads.append(browser)
            return nil
        }
        let forkAPIVersion: @convention(c) () -> Int32 = { 27 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_add": unsafeBitCast(tabAdd, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_window_id": unsafeBitCast(tabWindowID, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_ext_actions": unsafeBitCast(extActions, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_fork_api_version": unsafeBitCast(forkAPIVersion, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
