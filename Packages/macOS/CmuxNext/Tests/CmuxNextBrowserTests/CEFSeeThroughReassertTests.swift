import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Leo's NIGHTLY painted the left chat pane fully opaque at the Mocha base for a while, then see-through again. cmux sent
/// the see-through switch once per browser; every event that can reset it in Chromium now sends it again
/// (`SeeThroughReassert`), and the color under the switch of a see-through cmux page carries the window's opacity.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFSeeThroughReassertTests {
    static let browser: Int32 = 31

    /// A see-through cmux page whose switch was sent once, the log cleared after.
    static func seeThroughPage(_ rig: Rig) throws -> CEFTab {
        let tab = try rig.attachedTab()
        tab.pageSeeThrough = true
        try #require(SwitchLog.transparent.last == 1, "SETUP: the cmux page is see-through")
        try #require(tab.seeThroughSent)
        SwitchLog.reset()
        return tab
    }

    @Test(arguments: SeeThroughReassert.allCases)
    func everyTriggerSendsTheSwitchAgainThoughTheMemoSaysOn(_ trigger: SeeThroughReassert) throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try Self.seeThroughPage(rig)
        tab.reassertSeeThrough(trigger)
        #expect(SwitchLog.transparent == [1], "\(trigger.rawValue): the switch goes again, the memo notwithstanding")
        #expect(SwitchLog.backgrounds.isEmpty, "the memo was on: only the switch, no color over it")
    }

    @Test func aMainFrameLoadStartSendsTheSwitchAgain() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try Self.seeThroughPage(rig)
        rig.runtime.handle(.loadingState(browser: Self.browser, loading: true, canGoBack: false, canGoForward: false))
        #expect(SwitchLog.transparent.last == 1)
        #expect(tab.seeThroughSent)
    }

    @Test func aCommitSendsTheSwitchAgain() throws {
        let rig = try Rig()
        defer { rig.close() }
        _ = try Self.seeThroughPage(rig)
        rig.runtime.handle(.loadStart(browser: Self.browser, url: "cmux-page://chat/index.html", fromPost: false))
        #expect(SwitchLog.transparent.last == 1, "a committed document, maybe in a new render process")
        #expect(!SwitchLog.transparent.contains(0), "a see-through cmux page is never sent opaque")
    }

    /// A settled cmux page (its document painted long ago) gets no `documentDidSettle` at a crash, so before this the
    /// cleared memo waited for the next load to send anything.
    @Test func aRendererEndSendsColorAndSwitchAgain() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try Self.seeThroughPage(rig)
        rig.runtime.handle(.renderTerminated(browser: Self.browser, status: 2, code: 9, text: "crashed"))
        #expect(SwitchLog.transparent.last == 1, "the next render process starts see-through")
        #expect(!SwitchLog.transparent.contains(0))
        #expect(tab.sentBackgroundBrowser == Self.browser && tab.seeThroughSent, "the memo is on again for this browser")
    }

    @Test func showingAgainAfterAHideSendsTheSwitchAgain() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try Self.seeThroughPage(rig)
        tab.setContentVisible(false)
        let afterHide = SwitchLog.transparent.count
        tab.setContentVisible(true)
        #expect(SwitchLog.transparent.count == afterHide + 1)
        #expect(SwitchLog.transparent.last == 1)
    }

    @Test func exitingFullscreenSendsTheSwitchAgain() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try Self.seeThroughPage(rig)
        rig.runtime.handle(.fullscreen(browser: Self.browser, entering: true))
        #expect(SwitchLog.transparent.isEmpty, "entering fullscreen does not reassert")
        rig.runtime.handle(.fullscreen(browser: Self.browser, entering: false))
        #expect(SwitchLog.transparent == [1], "exiting fullscreen reasserts see-through so the pane does not stay black")
        #expect(!SwitchLog.transparent.contains(0))
        #expect(tab.host.hostView.layer?.backgroundColor == nil)
    }

    /// A web page past its paint is opaque on its own color: nothing to send again.
    @Test func aSettledWebPageIsLeftOpaque() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.attachedTab()
        rig.runtime.handle(.loadStart(browser: Self.browser, url: "http://127.0.0.1:8000/page.html", fromPost: false))
        tab.documentDidSettle()
        try #require(SwitchLog.transparent.last == 0, "SETUP: the settled web page is opaque")
        SwitchLog.reset()
        for trigger in SeeThroughReassert.allCases { tab.reassertSeeThrough(trigger) }
        #expect(SwitchLog.transparent.isEmpty)
    }

    @Test func aForkWithoutTheSwitchIsNeverSentIt() throws {
        let rig = try Rig(forkAPI: 16)
        defer { rig.close() }
        let tab = try rig.attachedTab()
        tab.pageSeeThrough = true
        for trigger in SeeThroughReassert.allCases { tab.reassertSeeThrough(trigger) }
        #expect(SwitchLog.transparent.isEmpty)
    }

    @Test func theFallbackColorIsNeverMoreOpaqueThanTheWindow() {
        let mocha: UInt32 = 0xFF1E_1E2E
        #expect(PageBackground.seeThroughFallbackARGB(mocha, opacity: 0.9) == 0xE61E_1E2E)
        #expect(PageBackground.seeThroughFallbackARGB(mocha, opacity: 1) == mocha)
        #expect(PageBackground.seeThroughFallbackARGB(mocha, opacity: 0) == 0x001E_1E2E)
        #expect(PageBackground.seeThroughFallbackARGB(mocha, opacity: 7) == mocha, "clamped")
        #expect(PageBackground.seeThroughFallbackARGB(mocha, opacity: .nan) == mocha)
        #expect(PageBackground.seeThroughFallbackARGB(0x801E_1E2E, opacity: 0.9) == 0x801E_1E2E, "never raises alpha")
    }

    @Test func theLogLineNamesTriggerBrowserAndMemo() {
        let line = CEFTab.seeThroughReassertLine(trigger: .rendererGone, browser: 7, tab: "t1", memoOn: true, cmuxPage: true)
        #expect(line == "see-through reapplied trigger=renderer-gone browser=7 tab=t1 memo=on cmux-page=true")
        #expect(CEFTab.seeThroughReassertIsNotable(memoOn: true, cmuxPage: true), "a cmux page's resend is kept")
        #expect(CEFTab.seeThroughReassertIsNotable(memoOn: false, cmuxPage: false), "a memo found off is kept")
        #expect(!CEFTab.seeThroughReassertIsNotable(memoOn: true, cmuxPage: false), "a web page's routine resend is not")
    }

    // MARK: Rig (as CEFPageClosingGroundTests')

    @MainActor final class Rig {
        let runtime: CEFRuntime
        let root: URL
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)

        init(forkAPI: Int32 = 28) throws {
            SwitchLog.reset()
            SwitchLog.forkAPI = forkAPI
            root = FileManager.default.temporaryDirectory.appending(path: "cef-see-through-\(UUID().uuidString)", directoryHint: .isDirectory)
            runtime = CEFRuntime(shim: try SwitchLog.library(), storage: CEFProfileStorage(root: root))
        }

        func attachedTab() throws -> CEFTab {
            let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.ensureCreated(tab)
            let request = try #require(runtime.pendingWindows.keys.first)
            runtime.handle(.afterCreated(browser: CEFSeeThroughReassertTests.browser, request: request, window: 1))
            try #require(tab.browserID == CEFSeeThroughReassertTests.browser)
            tab.container.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            window.contentView?.addSubview(tab.container)
            return tab
        }

        func close() {
            window.contentView?.subviews.forEach { $0.removeFromSuperview() }
            window.closeAfterTest()
            try? FileManager.default.removeItem(at: root)
            // The runtime is `unowned` in its tabs and hosts: each rig lives to the end of the test process.
            Self.kept.append(self)
        }

        static var kept: [Rig] = []
    }
}

/// What the fake shim was asked (main thread).
private nonisolated enum SwitchLog {
    nonisolated(unsafe) static var backgrounds: [UInt32] = []
    nonisolated(unsafe) static var transparent: [Int32] = []
    nonisolated(unsafe) static var forkAPI: Int32 = 28

    static func reset() {
        backgrounds = []
        transparent = []
    }

    static func library() throws -> CEFShimLibrary {
        let version: @convention(c) () -> Int32 = { SwitchLog.forkAPI }
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let background: @convention(c) (Int32, UInt32) -> Int32 = { _, argb in
            SwitchLog.backgrounds.append(argb)
            return 1
        }
        let setTransparent: @convention(c) (Int32, Int32) -> Int32 = { _, on in
            SwitchLog.transparent.append(on)
            return 1
        }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_fork_api_version": unsafeBitCast(version, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_browser_set_background_color": unsafeBitCast(background, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_set_transparent_background": unsafeBitCast(setTransparent, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
