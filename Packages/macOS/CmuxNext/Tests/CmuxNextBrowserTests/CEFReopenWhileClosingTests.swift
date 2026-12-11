import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Leo, NIGHTLY 2026-12-09: "i closed a few chromium tabs then reopned them real quick and saw" "Can't open this
/// page / The Chromium engine is not available in this build." A closed tab keeps its browser and its place in its
/// pane host until Chromium reports the close (`CEFTab.browserDidClose`), and a tab opened in that time joined the
/// window next to a closing browser: Chromium refused the `tab_add` (0) and the tab failed (`CEFTab.creationFailed`).
/// The stand-in shim refuses a `tab_add` next to a browser whose close was sent, as Chromium does.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFReopenWhileClosingTests {
    /// Some of a pane's tabs close and one reopens at once: it joins next to a browser that stays.
    @Test func aTabReopenedWhileSomeTabsCloseJoinsNextToALiveBrowser() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let rig = try Self.liveHost(runtime, tabs: 3)
        let (first, second, third) = (rig.tabs[0], rig.tabs[1], rig.tabs[2])
        first.close()
        second.close()
        #expect(ClosingSpyShim.closed == [10, 100])

        let reopened = rig.open(runtime)

        #expect(third.browserID == 101)
        #expect(ClosingSpyShim.added.map(\.anchor) == [101], "joined next to the browser that stays")
        #expect(ClosingSpyShim.refused == 0)
        #expect(reopened.browserID != nil)
        #expect(!Self.failed(reopened))
    }

    /// Every tab of a pane closes and as many reopen within the close (0 s): each waits for the window to end,
    /// none fails; when its last browser closed the first makes a new window and the rest join it.
    @Test(arguments: [1, 3])
    func tabsReopenedWhileTheirWindowClosesGetANewWindow(count: Int) throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let rig = try Self.liveHost(runtime, tabs: count)
        let closing = rig.tabs.compactMap(\.browserID)
        for tab in rig.tabs { tab.close() }

        let reopened = (0..<count).map { _ in rig.open(runtime) }

        #expect(ClosingSpyShim.refused == 0, "no tab_add next to a closing browser")
        #expect(reopened.allSatisfy { !Self.failed($0) }, "no tab shows the engine unavailable")
        #expect(reopened.allSatisfy { $0.browserID == nil })
        #expect(rig.host.waitingForClosingWindow.count == count)
        #expect(ClosingSpyShim.createWindowCalls == 1, "no window yet beside the closing one")

        for browser in closing { runtime.handle(.beforeClose(browser: browser)) }
        rig.endTurn()
        #expect(ClosingSpyShim.createWindowCalls == 2, "the first reopened tab made a new window")
        let request = try #require(runtime.pendingWindows.first { $0.value === rig.host }?.key)
        ClosingSpyShim.windows[50] = 2
        runtime.handle(.afterCreated(browser: 50, request: request, window: 2))
        rig.endTurn()

        #expect(rig.host.isLive)
        #expect(reopened.allSatisfy { $0.browserID != nil }, "every reopened tab has its browser")
        #expect(reopened.allSatisfy { !Self.failed($0) })
        #expect(ClosingSpyShim.refused == 0)
        #expect(rig.host.waitingForClosingWindow.isEmpty)
    }

    /// A close Chromium never reports: at the wait's bound the tab makes a window of its own, never fails.
    @Test func aTabWaitingForAWindowWhoseCloseNeverComesGetsAWindowAtTheBound() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let rig = try Self.liveHost(runtime, tabs: 1)
        var delayed: [@MainActor @Sendable () -> Void] = []
        rig.host.afterDelay = { _, run in delayed.append(run) }
        rig.tabs[0].close()

        let reopened = rig.open(runtime)
        #expect(delayed.count == 1 && reopened.browserID == nil && !Self.failed(reopened))
        for run in delayed { run() }

        #expect(ClosingSpyShim.createWindowCalls == 2, "a window of its own at the bound")
        #expect(!Self.failed(reopened))
        #expect(rig.host.waitingForClosingWindow.isEmpty)
    }

    /// A tab reopened and closed again while the window closes is not made at all.
    @Test func aWaitingTabThatClosesIsNotMade() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let rig = try Self.liveHost(runtime, tabs: 1)
        rig.tabs[0].close()
        let reopened = rig.open(runtime)
        reopened.close()

        runtime.handle(.beforeClose(browser: 10))
        rig.endTurn()

        #expect(ClosingSpyShim.createWindowCalls == 1)
        #expect(ClosingSpyShim.refused == 0)
    }

    // MARK: Fixtures

    static func failed(_ tab: CEFTab) -> Bool {
        if case .failed = tab.state.phase { return true }
        return false
    }

    @MainActor final class Rig {
        let host: CEFPaneHost
        let container: NSView
        var tabs: [CEFTab] = []
        var queued: [@MainActor @Sendable () -> Void] = []

        init(host: CEFPaneHost, container: NSView) {
            self.host = host
            self.container = container
        }

        func endTurn() { while !queued.isEmpty { queued.removeFirst()() } }

        /// A tab opened in the pane and shown, its browser made after the frame (`createDeferred`).
        @discardableResult
        func open(_ runtime: CEFRuntime) -> CEFTab {
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.present(tab, in: container)
            host.createDeferred()
            return tab
        }
    }

    /// A runtime that outlives the test (as in `CEFDeferredTabShowTests`).
    static func runtime() throws -> (CEFRuntime, URL) {
        ClosingSpyShim.reset()
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-reopen-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try ClosingSpyShim.library(), storage: CEFProfileStorage(root: root))
        _ = Unmanaged.passRetained(runtime)
        ClosingSpyShim.runtime = runtime
        return (runtime, root)
    }

    /// A pane with `tabs` Chromium tabs in its live window (browser 10 its first; the rest from `tab_add`).
    static func liveHost(_ runtime: CEFRuntime, tabs count: Int) throws -> Rig {
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let rig = Rig(host: host, container: NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
        host.endOfTurn = { [rig] in rig.queued.append($0) }
        rig.tabs.append(rig.open(runtime))
        ClosingSpyShim.windows[10] = 1
        runtime.handle(.afterCreated(browser: 10, request: try #require(runtime.pendingWindows.keys.first), window: 1))
        rig.endTurn()
        for _ in 1..<max(count, 1) { rig.tabs.append(rig.open(runtime)); rig.endTurn() }
        #expect(host.isLive)
        #expect(rig.tabs.allSatisfy { $0.browserID != nil })
        ClosingSpyShim.added = []
        return rig
    }
}

/// Stand-in shim functions: `cmux_shim_create_window` counts its calls and reports the browser started;
/// `cmux_shim_close` records the browser and marks it closing (Chromium reports the close later, `beforeClose`);
/// `cmux_shim_tab_add` refuses (0) next to a closing browser, as Chromium does once a window is going, and
/// otherwise runs the new tab's OnAfterCreated and returns a new browser; `cmux_shim_tab_window_id` answers from
/// `windows`; every other function does nothing and returns 0.
private nonisolated enum ClosingSpyShim {
    nonisolated(unsafe) static var added: [(anchor: Int32, activate: Int32)] = []
    nonisolated(unsafe) static var closed: [Int32] = []
    nonisolated(unsafe) static var closing: Set<Int32> = []
    nonisolated(unsafe) static var refused = 0
    nonisolated(unsafe) static var nextBrowser: Int32 = 100
    nonisolated(unsafe) static var createWindowCalls = 0
    nonisolated(unsafe) static var windows: [Int32: Int32] = [:]
    nonisolated(unsafe) static weak var runtime: CEFRuntime?

    static func reset() {
        added = []
        closed = []
        closing = []
        refused = 0
        nextBrowser = 100
        createWindowCalls = 0
        windows = [:]
        runtime = nil
    }

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in
            ClosingSpyShim.createWindowCalls += 1
            return 1
        }
        let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { anchor, _, _, activate in
            ClosingSpyShim.added.append((anchor, activate))
            guard !ClosingSpyShim.closing.contains(anchor) else {
                ClosingSpyShim.refused += 1
                return 0
            }
            let browser = ClosingSpyShim.nextBrowser
            ClosingSpyShim.nextBrowser += 1
            let window = ClosingSpyShim.windows[anchor] ?? 1
            ClosingSpyShim.windows[browser] = window
            MainActor.assumeIsolated {
                ClosingSpyShim.runtime?.handle(.afterCreated(browser: browser, request: 0, window: window))
            }
            return browser
        }
        let close: @convention(c) (Int32) -> Void = { browser in
            ClosingSpyShim.closed.append(browser)
            ClosingSpyShim.closing.insert(browser)
        }
        let tabWindowID: @convention(c) (Int32) -> Int32 = { ClosingSpyShim.windows[$0] ?? 0 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_add": unsafeBitCast(tabAdd, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_close": unsafeBitCast(close, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_window_id": unsafeBitCast(tabWindowID, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
