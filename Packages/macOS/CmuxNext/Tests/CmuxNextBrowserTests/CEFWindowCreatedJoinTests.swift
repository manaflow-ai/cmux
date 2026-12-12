import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression tests for the Restart-to-Update browser restore race:
/// In CEF (`ChromeBrowserDelegate::CreateBrowserHost`), `browser_host->Attach(...)` invokes
/// `OnAfterCreated()` (`CEFPaneHost.windowCreated`) *before* `browser_host->SetBrowser(browser)`
/// attaches the Chromium `Browser*`. While inside `OnAfterCreated`, `FindTab(browser)` returns no
/// `Browser*`, so `cmux_tab_window_id`, `cmux_tab_add`, and `cmux_tab_activate` all return `0`.
/// Any restored tab queued while the window was `.creating` (including one that took a `.creating`
/// spare window) used to call `tab_add` synchronously inside `windowCreated`, get `0`, and flash
/// "Can't open this page / The Chromium engine is not available in this build." until Refresh.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFWindowCreatedJoinTests {
    static let youtube = URL(string: "https://www.youtube.com/watch?v=dLED8z8tMhQ")!

    /// A tab queued while its pane's Chromium window is `.creating` must not call `tab_add` inside
    /// `OnAfterCreated` (where `Browser*` is not yet attached); it joins at end-of-turn once
    /// `SetBrowser` has run, never showing the Chromium-unavailable error page.
    @Test func tabWaitingForCreatingWindowJoinsAfterOnAfterCreatedWithoutEngineError() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }

        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        var endOfTurn: [@MainActor @Sendable () -> Void] = []
        host.endOfTurn = { endOfTurn.append($0) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        let first = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(first)
        host.present(first, in: container)
        host.createDeferred()
        let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)

        // Restored YouTube tab shows while the pane's window is still `.creating`.
        let restored = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        restored.load(Self.youtube)
        host.add(restored)
        host.present(restored, in: container)
        host.createDeferred()
        #expect(restored.browserID == nil && restored.isCreationPending)

        // Simulate CEF's `OnAfterCreated`: `SetBrowser(browser)` has NOT run yet (`windows[10]` is absent).
        runtime.handle(.afterCreated(browser: 10, request: request, window: 0))
        #expect(WindowCreatedSpyShim.refusedTabAdds == 0, "tab_add must not run inside OnAfterCreated before SetBrowser")
        #expect(restored.state.loadError == nil, "restored tab must not flash the Chromium-unavailable error")

        // CEF returns from `Attach()` and executes `browser_host->SetBrowser(browser)`.
        WindowCreatedSpyShim.windows[10] = 42
        while !endOfTurn.isEmpty { endOfTurn.removeFirst()() }

        #expect(restored.browserID != nil, "restored tab joined the live window automatically")
        #expect(restored.state.loadError == nil, "no error screen shown")
        #expect(WindowCreatedSpyShim.refusedTabAdds == 0)
        #expect(WindowCreatedSpyShim.added.map(\.url) == [Self.youtube.absoluteString])
        #expect(WindowCreatedSpyShim.added.map(\.activate) == [1])
        #expect(host.owns(window: 42), "window id refreshed after SetBrowser")
    }

    /// Restart-to-Update spare-window race: a restored tab takes a spare window while it is still
    /// `.creating`. When `OnAfterCreated` fires before `SetBrowser`, the restored tab waits until
    /// end-of-turn and loads YouTube automatically without manual Refresh.
    @Test func restoredTabTakingCreatingSpareWindowLoadsAutomaticallyAfterSetBrowser() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(runtime.spareWindow.prepare(runtime: runtime))
        let spare = try #require(runtime.spareWindow.host)
        var endOfTurn: [@MainActor @Sendable () -> Void] = []
        spare.endOfTurn = { endOfTurn.append($0) }
        let request = try #require(runtime.pendingWindows.first { $0.value === spare }?.key)

        // Restored tab takes the still-`.creating` spare window.
        let key = CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-\(UUID().uuidString)"), profile: .default)
        let host = runtime.host(for: key)
        #expect(host === spare)
        let restored = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        restored.load(Self.youtube)
        host.add(restored)
        host.present(restored, in: NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600)))
        host.createDeferred()
        #expect(restored.isCreationPending && restored.browserID == nil)

        // `OnAfterCreated` fires before `SetBrowser`.
        runtime.handle(.afterCreated(browser: 10, request: request, window: 0))
        #expect(WindowCreatedSpyShim.refusedTabAdds == 0)
        #expect(restored.state.loadError == nil)

        // `SetBrowser` attaches the Chromium `Browser*`, then end-of-turn runs.
        WindowCreatedSpyShim.windows[10] = 77
        while !endOfTurn.isEmpty { endOfTurn.removeFirst()() }

        #expect(restored.browserID != nil)
        #expect(restored.state.loadError == nil)
        #expect(WindowCreatedSpyShim.added.map(\.url) == [Self.youtube.absoluteString])
        #expect(host.owns(window: 77))
    }

    /// If a `.live` host's anchor browser lost its Chromium `Browser*` (`tabWindowID == 0` and
    /// `tab_add` returns 0), `addToWindow` falls back to creating a fresh Chromium window rather
    /// than flashing "The Chromium engine is not available in this build."
    @Test func staleLiveAnchorWithNoChromiumBrowserCreatesFreshWindowInsteadOfError() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }

        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        var endOfTurn: [@MainActor @Sendable () -> Void] = []
        host.endOfTurn = { endOfTurn.append($0) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        let first = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(first)
        host.present(first, in: container)
        host.createDeferred()
        let firstReq = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
        WindowCreatedSpyShim.windows[10] = 1
        runtime.handle(.afterCreated(browser: 10, request: firstReq, window: 1))
        while !endOfTurn.isEmpty { endOfTurn.removeFirst()() }
        #expect(host.isLive)

        // Simulate Chromium detaching/closing browser 10 before OnBeforeClose arrives in Swift.
        WindowCreatedSpyShim.windows[10] = nil
        WindowCreatedSpyShim.createWindowCalls = 0

        let second = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        second.load(Self.youtube)
        host.add(second)
        host.present(second, in: container)
        host.createDeferred()

        #expect(second.state.loadError == nil, "stale anchor must recover with a new window, not show engine-unavailable")
        #expect(WindowCreatedSpyShim.createWindowCalls == 1)
        let secondReq = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
        WindowCreatedSpyShim.windows[20] = 2
        runtime.handle(.afterCreated(browser: 20, request: secondReq, window: 2))
        while !endOfTurn.isEmpty { endOfTurn.removeFirst()() }
        #expect(second.browserID == 20)
        #expect(second.state.loadError == nil)
    }

    /// Genuine permanent creation failure (`cmux_shim_create_window` returning 0) still reports
    /// the load error so permanent unavailability is never silently swallowed.
    @Test func genuineCreateWindowFailureStillReportsLoadError() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }

        WindowCreatedSpyShim.refuseCreateWindow = true
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.load(Self.youtube)
        host.add(tab)
        host.present(tab, in: NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600)))
        host.createDeferred()

        #expect(tab.browserID == nil)
        #expect(tab.state.loadError?.message == Strings.cefUnavailable)
    }

    private static func runtime() throws -> (CEFRuntime, URL) {
        WindowCreatedSpyShim.reset()
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-window-created-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try WindowCreatedSpyShim.library(), storage: CEFProfileStorage(root: root))
        _ = Unmanaged.passRetained(runtime)
        WindowCreatedSpyShim.runtime = runtime
        return (runtime, root)
    }
}

/// Stand-in shim modeling CEF's `FindTab(browser)` invariant: `cmux_shim_tab_window_id` and
/// `cmux_shim_tab_add` succeed only when `windows[anchor]` is non-zero (i.e. `SetBrowser` has run).
private nonisolated enum WindowCreatedSpyShim {
    nonisolated(unsafe) static var added: [(anchor: Int32, url: String, activate: Int32)] = []
    nonisolated(unsafe) static var refusedTabAdds = 0
    nonisolated(unsafe) static var createWindowCalls = 0
    nonisolated(unsafe) static var refuseCreateWindow = false
    nonisolated(unsafe) static var nextBrowser: Int32 = 100
    nonisolated(unsafe) static var windows: [Int32: Int32] = [:]
    nonisolated(unsafe) static weak var runtime: CEFRuntime?

    static func reset() {
        added = []
        refusedTabAdds = 0
        createWindowCalls = 0
        refuseCreateWindow = false
        nextBrowser = 100
        windows = [:]
        runtime = nil
    }

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in
            WindowCreatedSpyShim.createWindowCalls += 1
            return WindowCreatedSpyShim.refuseCreateWindow ? 0 : 1
        }
        let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { anchor, url, _, activate in
            let urlString = url.map(String.init(cString:)) ?? ""
            guard let window = WindowCreatedSpyShim.windows[anchor], window != 0 else {
                WindowCreatedSpyShim.refusedTabAdds += 1
                return 0
            }
            WindowCreatedSpyShim.added.append((anchor, urlString, activate))
            let browser = WindowCreatedSpyShim.nextBrowser
            WindowCreatedSpyShim.nextBrowser += 1
            WindowCreatedSpyShim.windows[browser] = window
            MainActor.assumeIsolated {
                WindowCreatedSpyShim.runtime?.handle(.afterCreated(browser: browser, request: 0, window: window))
            }
            return browser
        }
        let tabWindowID: @convention(c) (Int32) -> Int32 = { WindowCreatedSpyShim.windows[$0] ?? 0 }
        let forkAPIVersion: @convention(c) () -> Int32 = { 44 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_add": unsafeBitCast(tabAdd, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_window_id": unsafeBitCast(tabWindowID, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_fork_api_version": unsafeBitCast(forkAPIVersion, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
