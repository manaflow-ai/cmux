import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// CMUX-2254, Chromium half: Reload, Back, Forward or a typed address on a hung page went to the hung renderer, which
/// never ran it: the "Page unresponsive" card went away and the page stayed frozen. The way out ends the renderer
/// first (as the card's Exit page does) and runs on the new one, once the end is reported.
@MainActor @Suite(.serialized) struct CEFHungPageExitTests {
    static let browser: Int32 = 31

    /// Reload on a hung page ends its renderer and sends nothing to it; the reload runs after the end, once.
    @Test func reloadOnAHungPageEndsItsRendererThenLoadsOnTheNewOne() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.hungTab()

        tab.reload()
        #expect(HangSpy.calls == ["reply 31 1"], "the hung renderer is ended, not asked to reload")

        rig.runtime.handle(.renderTerminated(browser: Self.browser, status: 1, code: 0, text: ""))
        #expect(HangSpy.calls.dropFirst().count == 1, "one navigation after the end: \(HangSpy.calls)")
        #expect(HangSpy.calls.last.map(Self.navigates) == true, "the reload runs on the new renderer: \(HangSpy.calls)")
        #expect(!tab.state.isUnresponsive)
    }

    /// Back on a hung page whose end is already asked for (the card's Exit page) asks for no second end: it waits for
    /// that one and runs after it.
    @Test func backAfterExitPageWaitsForTheSameEnd() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.hungTab()

        tab.answerUnresponsivePage(terminate: true)
        tab.goBack()
        #expect(HangSpy.calls == ["reply 31 1"], "one end, no back sent to the hung renderer")

        rig.runtime.handle(.renderTerminated(browser: Self.browser, status: 1, code: 0, text: ""))
        #expect(HangSpy.calls.last == "back 31", "Back runs after the end: \(HangSpy.calls)")
    }

    /// A page that answered meanwhile (Chromium holds no hang callback, the reply is 0) gets the reload itself.
    @Test func aPageThatAnsweredMeanwhileReloadsAsUsual() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.hungTab()
        HangSpy.holdsHang = false

        tab.reload()
        #expect(HangSpy.calls == ["reply 31 1", "reload 31"])
    }

    private static func navigates(_ call: String) -> Bool {
        call == "reload 31" || call.hasPrefix("load 31 ")
    }

    // MARK: Rig

    @MainActor final class Rig {
        let runtime: CEFRuntime
        let root: URL

        init() throws {
            HangSpy.reset()
            root = FileManager.default.temporaryDirectory.appending(path: "cef-hung-exit-\(UUID().uuidString)", directoryHint: .isDirectory)
            runtime = CEFRuntime(shim: try HangSpy.library(), storage: CEFProfileStorage(root: root))
        }

        /// A tab with its browser, a loaded page, and Chromium's "Page unresponsive" report; the spy's log starts empty.
        func hungTab() throws -> CEFTab {
            let browser = CEFHungPageExitTests.browser
            let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.ensureCreated(tab)
            let request = try #require(runtime.pendingWindows.keys.first)
            runtime.handle(.afterCreated(browser: browser, request: request, window: 1))
            try #require(tab.browserID == browser)
            runtime.handle(.loadingState(browser: browser, loading: true, canGoBack: false, canGoForward: false))
            runtime.handle(.loadStart(browser: browser, url: "https://a.example/", fromPost: false))
            runtime.handle(.loadEnd(browser: browser, httpStatus: 200))
            runtime.handle(.loadingState(browser: browser, loading: false, canGoBack: true, canGoForward: false))
            runtime.handle(.renderUnresponsive(browser: browser))
            try #require(tab.state.isUnresponsive)
            HangSpy.calls = []
            return tab
        }

        func close() {
            try? FileManager.default.removeItem(at: root)
            // The runtime is `unowned` in its tabs: it lives to the end of the test process (`CEFFirstPaintBaseTests.Rig`).
            Self.kept.append(self)
        }

        static var kept: [Rig] = []
    }
}

/// The fake shim: what the tab sent to its browser (an answer to the hang, reload, back, load), in order. Chromium holds
/// the hang's callback (`unresponsive_reply` answers 1) while `holdsHang` is set.
private nonisolated enum HangSpy {
    nonisolated(unsafe) static var calls: [String] = []
    nonisolated(unsafe) static var holdsHang = true

    static func reset() {
        calls = []
        holdsHang = true
    }

    static func library() throws -> CEFShimLibrary {
        let version: @convention(c) () -> Int32 = { 29 }
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let reply: @convention(c) (Int32, Int32) -> Int32 = { browser, terminate in
            HangSpy.calls.append("reply \(browser) \(terminate)")
            guard HangSpy.holdsHang else { return 0 }
            HangSpy.holdsHang = false
            return 1
        }
        let reload: @convention(c) (Int32) -> Void = { HangSpy.calls.append("reload \($0)") }
        let back: @convention(c) (Int32) -> Void = { HangSpy.calls.append("back \($0)") }
        let forward: @convention(c) (Int32) -> Void = { HangSpy.calls.append("forward \($0)") }
        let load: @convention(c) (Int32, UnsafePointer<CChar>?) -> Void = { browser, url in
            HangSpy.calls.append("load \(browser) \(url.map { String(cString: $0) } ?? "")")
        }
        let one: @convention(c) () -> Int32 = { 1 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_fork_api_version": unsafeBitCast(version, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_unresponsive_reply": unsafeBitCast(reply, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_reload", "cmux_shim_reload_ignore_cache": unsafeBitCast(reload, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_go_back": unsafeBitCast(back, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_go_forward": unsafeBitCast(forward, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_load_url": unsafeBitCast(load, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_add_document_script", "cmux_shim_add_page_channel", "cmux_shim_tab_set_frozen",
                 "cmux_shim_tab_send_click", "cmux_shim_tab_set_color_scheme":
                unsafeBitCast(one, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
