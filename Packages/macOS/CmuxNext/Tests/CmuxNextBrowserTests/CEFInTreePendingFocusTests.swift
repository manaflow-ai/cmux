import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression coverage for stuck `CEFTab.pendingFocus` on unparked or reactivated in-tree tabs
/// causing an 8-second `CreationInputCoordinator` hold (`BrowserTab.pageReady == false`).
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesHeld)
struct CEFInTreePendingFocusTests {
    private final class KeyView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private final class ShownInTreeWindow: NSWindow, FocusRouting {
        var routeInFlight: FocusRoute?
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { .visible }

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            let routeTarget = routeInFlight != nil ? responder : nil
            if InTreePages.shared.focus.refuses(responder, in: self, event: nil, focusModelApplies: false, focusedPane: { nil },
                                                paneOf: { _ in nil }, routeTarget: routeTarget) { return false }
            return super.makeFirstResponder(responder)
        }
    }

    private nonisolated static func makeShim() throws -> CEFShimLibrary {
        let version: @convention(c) () -> Int32 = { 39 }
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let tabActivate: @convention(c) (Int32) -> Int32 = { _ in 1 }
        let setFocus: @convention(c) (Int32, Int32) -> Void = { _, _ in }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_fork_api_version": unsafeBitCast(version, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_activate": unsafeBitCast(tabActivate, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_set_focus": unsafeBitCast(setFocus, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }

    @Test func unparkedAndKeyboardHoldingInTreeTabClearsPendingFocusAndReportsPageReady() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-intree-focus-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = CEFRuntime(shim: try Self.makeShim(), storage: CEFProfileStorage(root: root))
        let window = ShownInTreeWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400),
                                       styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)

        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-reactivate"), profile: .default), runtime: runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.keyWindows = CEFKeyWindows(keyWindow: { [weak window] in window }, makeKey: { _ in })
        tab.contentView.frame = content.bounds
        host.add(tab)
        host.ensureCreated(tab)
        let request = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: 21, request: request, window: 1))
        tab.hasDocument = true

        let contents = KeyView(frame: content.bounds)
        let widget = KeyView(frame: content.bounds)
        contents.addSubview(widget)
        var scheduled: [@MainActor @Sendable () -> Void] = []
        host.hostView.inTree.schedule = { scheduled.append($0) }
        let calls = CEFInTreeCalls(setInTreeHosting: { browser, container in
            guard let container, browser == 21 else { contents.removeFromSuperview(); return nil }
            if contents.superview !== container {
                contents.frame = container.bounds
                container.addSubview(contents, positioned: .below, relativeTo: nil)
            }
            return contents
        }, contentView: { browser in browser == 21 ? widget : nil })

        content.addSubview(tab.contentView)
        host.present(tab, in: tab.contentView)
        tab.appearedThisTurn = false
        #expect(host.hostView.inTree.pageWindowCreated(browser: 21, calls: calls))
        for block in scheduled { block() }
        scheduled.removeAll()
        try #require(tab.canTakeKeys)

        // 1. setContentVisible(true) when !isOccluded grants pendingFocus recorded while parked off-screen.
        _ = window.makeFirstResponder(nil)
        var readyCount = 0
        tab.onReadyForKeys = { readyCount += 1 }
        tab.keepFocusAsk()
        try #require(tab.pendingFocus && !tab.isContentHidden && !tab.pageReady)
        tab.setContentVisible(true)
        #expect(!tab.pendingFocus)
        #expect(window.firstResponder === widget)
        #expect(tab.pageReady)
        #expect(readyCount == 1)

        // 2. In-tree widget already holding keyboard reports pageReady == true and chromiumRequestsFocus clears pendingFocus.
        tab.keepFocusAsk()
        try #require(tab.pendingFocus && tab.inTreeViewHasKeyboard)
        #expect(tab.pageReady)
        scheduled.removeAll()
        #expect(tab.chromiumRequestsFocus(.navigation))
        for block in scheduled { block() }
        scheduled.removeAll()
        #expect(!tab.pendingFocus)
        #expect(readyCount == 2)

        // 3. setFocused(true) clearing a prior pendingFocus notifies onReadyForKeys.
        tab.keepFocusAsk()
        tab.setFocused(true)
        #expect(!tab.pendingFocus)
        #expect(readyCount == 3)
    }

    private nonisolated final class DevToolsAndFocusSpy {
        nonisolated(unsafe) static var active: DevToolsAndFocusSpy?
        nonisolated(unsafe) var forkVersion: Int32 = 24
        nonisolated(unsafe) var devToolsMethods: [String] = []
        nonisolated(unsafe) var focusedBrowsers: [Int32] = []
        nonisolated(unsafe) var nextCallID: Int32 = 1

        static func makeShim() throws -> CEFShimLibrary {
            let version: @convention(c) () -> Int32 = { DevToolsAndFocusSpy.active?.forkVersion ?? 24 }
            let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
            let tabActivate: @convention(c) (Int32) -> Int32 = { _ in 1 }
            let setFocus: @convention(c) (Int32, Int32) -> Void = { browser, focused in
                if focused == 1 { DevToolsAndFocusSpy.active?.focusedBrowsers.append(browser) }
            }
            let setEmbedderActive: @convention(c) (Int32, Int32) -> Int32 = { _, _ in 1 }
            let devToolsCall: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, method, _ in
                if let method { DevToolsAndFocusSpy.active?.devToolsMethods.append(String(cString: method)) }
                guard let spy = DevToolsAndFocusSpy.active else { return 1 }
                defer { spy.nextCallID += 1 }
                return spy.nextCallID
            }
            let nothing: @convention(c) () -> Int = { 0 }
            return try CEFShimLibrary.resolving { name in
                switch name {
                case "cmux_shim_fork_api_version": unsafeBitCast(version, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_tab_activate": unsafeBitCast(tabActivate, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_set_focus": unsafeBitCast(setFocus, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_browser_set_embedder_active": unsafeBitCast(setEmbedderActive, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_devtools_call": unsafeBitCast(devToolsCall, to: UnsafeMutableRawPointer.self)
                default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
                }
            }
        }
    }

    @Test func frozenSparePlaceholderQueuesNoAsyncDevToolsBridgesAndChildWindowDocumentArrivedGrantsPendingFocus() async throws {
        InTreePages.shared.setForTesting(requested: false, engine: .supported)
        defer {
            InTreePages.shared.setForTesting(requested: nil)
            DevToolsAndFocusSpy.active = nil
        }
        let spy = DevToolsAndFocusSpy()
        spy.forkVersion = 24
        DevToolsAndFocusSpy.active = spy
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-placeholder-focus-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = CEFRuntime(shim: try DevToolsAndFocusSpy.makeShim(), storage: CEFProfileStorage(root: root))

        // 1. Frozen spare placeholder on fork API 24 sends only Page.setWebLifecycleState("frozen") even after async tasks yield.
        let spareHost = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "spare-\(UUID().uuidString)"), profile: .default), runtime: runtime)
        let blank = CEFTab(id: .random(), profile: .default, host: spareHost, runtime: runtime)
        spareHost.placeholder = blank
        spareHost.freezesPlaceholder = true
        spareHost.add(blank)
        spareHost.ensureCreated(blank)
        let spareReq = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: 77, request: spareReq, window: 1))
        for _ in 0..<20 { await Task.yield() }
        #expect(spy.devToolsMethods == ["Page.setWebLifecycleState"],
                "frozen spare placeholder must not queue post-freeze DevTools setup calls: \(spy.devToolsMethods)")

        // 2. Child-window tab whose pendingFocus is true when documentArrived() runs grants focus before firing onReadyForKeys.
        spy.forkVersion = 30
        let runtime30 = CEFRuntime(shim: try DevToolsAndFocusSpy.makeShim(), storage: CEFProfileStorage(root: root.appending(path: "v30")))
        let window = ShownInTreeWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400),
                                       styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)
        let childHost = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-child"), profile: .default), runtime: runtime30)
        let childTab = CEFTab(id: .random(), profile: .default, host: childHost, runtime: runtime30)
        childTab.keyWindows = CEFKeyWindows(keyWindow: { [weak window] in window }, makeKey: { _ in })
        childTab.contentView.frame = content.bounds
        childTab.pendingURL = URL(string: "cmux-page://cmux.agent/index.html")
        childHost.add(childTab)
        childHost.ensureCreated(childTab)
        let childReq = try #require(runtime30.pendingWindows.keys.first)
        runtime30.handle(.afterCreated(browser: 88, request: childReq, window: 2))
        content.addSubview(childTab.contentView)
        childHost.present(childTab, in: childTab.contentView)
        childTab.appearedThisTurn = false
        childTab.keepFocusAsk()
        try #require(childTab.presentation == .childWindow && childTab.pendingFocus && !childTab.hasDocument)

        var readyWhilePageReady = false
        childTab.onReadyForKeys = { readyWhilePageReady = childTab.pageReady && !childTab.pendingFocus }
        childTab.documentArrived()
        #expect(readyWhilePageReady, "child-window documentArrived must clear pendingFocus before notifying onReadyForKeys")
        #expect(spy.focusedBrowsers.contains(88))
    }
}
