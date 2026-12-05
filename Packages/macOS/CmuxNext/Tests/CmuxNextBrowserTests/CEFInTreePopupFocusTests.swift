import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// CMUX-1255 (Lawrence, 2026-12-04: "if i make a new window… the intree thing doesnt get focus"). A page's
/// `window.open` with window features opens a popup window (`BrowserPopupWindows.open`), which becomes key and asks for
/// its page's keyboard (`setFocused(true)`). Chromium made the popup a tab of its opener's window, so the ask is kept
/// until the popup moves into a window of its own (`awaitsWindowMove`). That window's placeholder page goes in tree at
/// the end of the turn it is made, before the move, and its attach grants nothing (the popup still awaits the move).
/// The move (`movePopupsIn`) then shows the popup in the container with no grant. In tree a page takes the keyboard only
/// through a grant (its Chromium window never becomes key: fork one-window patch, cef 46a061b9, on in cmux since
/// #72530), so the popup's page never had it: keys typed in a sign-in popup reached nothing until a click.
///
/// The stand-in fork keeps one Chromium window per host as the fork does: a window's active tab's WebContentsViewCocoa
/// (with its RenderWidgetHostViewCocoa once a navigation made one) is the in-tree container's bottom subview, a moved
/// tab joins the window, and an activation adopts the shown tab's view into the container.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesHeld) struct CEFInTreePopupFocusTests {
    typealias KeyView = CEFInTreeFirstLoadFocusTests.KeyView
    typealias CmuxWindow = CEFInTreeFirstLoadFocusTests.CmuxWindow

    static let openerBrowser: Int32 = 80
    static let popupBrowser: Int32 = 90
    static let placeholderBrowser: Int32 = 91

    /// The fork's side of the popup host's Chromium window.
    final class StandInWindow {
        final class Page {
            let contents = KeyView()
            var widget: KeyView?
        }

        var pages: [Int32: Page] = [:]
        var active: Int32?
        weak var container: NSView?

        var calls: CEFInTreeCalls {
            CEFInTreeCalls(setInTreeHosting: { [self] browser, container in
                self.container = container
                guard let container else {
                    pages.values.forEach { $0.contents.removeFromSuperview() }
                    return nil
                }
                return adopt(browser, in: container)
            }, contentView: { [self] browser in pages[browser]?.widget })
        }

        /// `-inTreeAdopt`: `browser`'s WebContentsViewCocoa replaces every other tab's in the container.
        @discardableResult
        func adopt(_ browser: Int32, in container: NSView) -> NSView? {
            guard let page = pages[browser] else { return nil }
            for (id, other) in pages where id != browser { other.contents.removeFromSuperview() }
            page.contents.frame = container.bounds
            if page.contents.superview !== container { container.addSubview(page.contents, positioned: .below, relativeTo: nil) }
            active = browser
            return page.contents
        }
    }

    nonisolated enum Fork {
        @MainActor static var window = StandInWindow()
        nonisolated(unsafe) static var focused: [Int32] = []
    }

    static func runtime() throws -> (CEFRuntime, URL) {
        Fork.window = StandInWindow()
        Fork.focused = []
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let setFocus: @convention(c) (Int32, Int32) -> Void = { browser, focused in if focused == 1 { Fork.focused.append(browser) } }
        // `cmux_tab_move_to_window`: the popup's tab joins the popup host's window (its page keeps its views).
        let move: @convention(c) (Int32, Int32, Int32) -> Int32 = { browser, _, _ in
            MainActor.assumeIsolated {
                let page = StandInWindow.Page()
                page.widget = KeyView()
                page.contents.addSubview(page.widget!)
                Fork.window.pages[browser] = page
            }
            return 1
        }
        // `tab_activate`: the window shows that tab; in tree the fork adopts its view into the container.
        let activate: @convention(c) (Int32) -> Int32 = { browser in
            MainActor.assumeIsolated {
                if let container = Fork.window.container, Fork.window.pages[browser] != nil { Fork.window.adopt(browser, in: container) }
            }
            return 1
        }
        let nothing: @convention(c) () -> Int = { 0 }
        let shim = try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_set_focus": unsafeBitCast(setFocus, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_move_to_window": unsafeBitCast(move, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_activate": unsafeBitCast(activate, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-popup-focus-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: shim, storage: CEFProfileStorage(root: root))
        FocusSpyShim.runtimes.append(runtime)
        return (runtime, root)
    }

    /// A popup page in its own popup window, with the hosts and window that keep it alive.
    struct Shown {
        let runtime: CEFRuntime
        let root: URL
        let openerHost: CEFPaneHost
        let popupHost: CEFPaneHost
        let popup: CEFTab
        let window: CmuxWindow
    }

    /// The failing order of CMUX-1255: the opener's page opens a popup; the popup window shows it and is key, and asks
    /// for its keyboard; the popup's own Chromium window is made (its placeholder goes in tree) and the popup moves into
    /// it.
    nonisolated(unsafe) static var trace: [String] = []
    static func dump(_ shown: Shown) -> String {
        let t = shown.popupHost.hostView.inTree
        return "phase=\(t.phaseLabel) hidden=\(String(describing: t.container?.isHidden)) inTree=\(t.isInTree) popup=\(String(describing: shown.popup.browserID)) visible=\(String(describing: shown.popupHost.visibleTab?.browserID)) trace=\(trace.suffix(40).joined(separator: " | "))"
    }
    static func showPopup() async throws -> Shown {
        Self.trace = []
        BrowserLifecycleTrace.shared.configure { tab, event in Self.trace.append("\(tab.prefix(6)) \(event)") }
        let (runtime, root) = try Self.runtime()
        var handedOff = false
        var openedWindow: CmuxWindow?
        defer {
            if !handedOff {
                openedWindow?.closeAfterTest()
                try? FileManager.default.removeItem(at: root)
            }
        }

        // The opener: a pane's page whose Chromium window is live.
        let openerHost = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let opener = CEFTab(id: .random(), profile: .default, host: openerHost, runtime: runtime)
        opener.contentView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        openerHost.add(opener)
        openerHost.ensureCreated(opener)
        let openerRequest = try #require(runtime.pendingWindows.first { $0.value === openerHost }?.key)
        runtime.handle(.afterCreated(browser: Self.openerBrowser, request: openerRequest, window: 1))

        // window.open with features: Chromium inserts the popup into the opener's window; cmux adopts it as a popup.
        openerHost.adoptPopup(browser: Self.popupBrowser, bounds: CGRect(x: 200, y: 200, width: 420, height: 320), opener: opener)
        let popupHost = try #require(runtime.hosts.values.first { $0.isPopupHost })
        let popup = try #require(popupHost.tabs.first { $0.browserID == Self.popupBrowser })
        try #require(popup.awaitsWindowMove)

        // The popup window shows the page and is key (`BrowserPopupWindows.open`), and asks for its keyboard.
        let window = CmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 320), styleMask: .borderless, backing: .buffered, defer: true)
        openedWindow = window
        popup.keyWindows = CEFKeyWindows(keyWindow: { window }, makeKey: { _ in })
        popup.contentView.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
        try #require(window.contentView).addSubview(popup.contentView)
        popup.setFocused(true)
        try #require(popup.pendingFocus, "the popup's ask was not kept while it awaits its move: the order of the bug is not reproduced")

        // The popup host's own Chromium window comes up with its placeholder; the fork's in-tree calls hold it.
        let request = try #require(runtime.pendingWindows.first { $0.value === popupHost }?.key)
        Fork.window.pages[Self.placeholderBrowser] = StandInWindow.Page()
        runtime.handle(.afterCreated(browser: Self.placeholderBrowser, request: request, window: 2))
        // The placeholder's in-tree request runs now, as it does at the end of the creation turn in the app, before the
        // popup's move (a task on the next turn).
        popupHost.hostView.inTree.schedule = { $0() }
        #expect(popupHost.hostView.inTree.pageWindowCreated(browser: Self.placeholderBrowser, calls: Fork.window.calls))
        try #require(popupHost.hostView.inTree.isInTree && popup.awaitsWindowMove,
                     "the placeholder did not go in tree before the popup's move: the order of the bug is not reproduced")
        let deadline = ContinuousClock.now + .seconds(2)
        while popup.awaitsWindowMove, ContinuousClock.now < deadline {
            await Task.yield()
        }

        try #require(!popup.awaitsWindowMove, "the popup never moved into its own window: the test proves nothing")
        handedOff = true
        return Shown(runtime: runtime, root: root, openerHost: openerHost, popupHost: popupHost, popup: popup, window: window)
    }

    /// CMUX-1255: the popup's page view has the popup window's keyboard, from cmux's grant.
    @Test func aPopupWindowsPageGetsTheKeyboardOnceItMovesIntoItsOwnWindow() async throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let shown = try await Self.showPopup()
        defer { shown.window.closeAfterTest(); try? FileManager.default.removeItem(at: shown.root) }
        let (popup, window) = (shown.popup, shown.window)

        let widget = try #require(Fork.window.pages[Self.popupBrowser]?.widget)
        try #require(widget.window === window, "the popup's page is not in the popup window's tree")
        #expect(window.firstResponder === widget,
                "the popup's page never took the popup window's keyboard (first responder \(String(describing: window.firstResponder)); \(popup.focusAskState)) DIAG \(Self.dump(shown))")
        #expect(Fork.focused.contains(Self.popupBrowser), "Chromium never focused the popup's page")
        #expect(!popup.pendingFocus, "the popup's ask is still kept")
    }

    /// CMUX-1256 ("if i click inside chrome contents, the intree window is not focused"): cmux takes an in-tree page's
    /// focus (`SetFocus(false)`: the focus moved to another window, as Cmd-N does), and the page's view gives up its
    /// window's first responder with it. Kept, the next grant found the view holding the keyboard and skipped, the focus
    /// model saw the responder in the page and asked nothing, and a press in the page changed no responder: Chromium
    /// never focused the page again.
    @Test func aPageCmuxBlursGivesUpItsWindowsKeyboardSoTheNextGrantFocusesIt() async throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let shown = try await Self.showPopup()
        defer { shown.window.closeAfterTest(); try? FileManager.default.removeItem(at: shown.root) }
        let (popup, window) = (shown.popup, shown.window)
        let widget = try #require(Fork.window.pages[Self.popupBrowser]?.widget)
        try #require(window.firstResponder === widget, "the page never had the keyboard: the test proves nothing")

        popup.setFocused(false)
        #expect(window.firstResponder !== widget, "Chromium's focus is gone but the page's view still has the window's keyboard")

        let grantsBefore = Fork.focused.filter { $0 == Self.popupBrowser }.count
        popup.setFocused(true)
        #expect(Fork.focused.filter { $0 == Self.popupBrowser }.count == grantsBefore + 1, "the grant was skipped: Chromium never focused the page again")
        #expect(window.firstResponder === widget, "DIAG \(Self.dump(shown))")
    }

    /// An extension's popup window (`chrome.windows.create` type popup: Bitwarden's passkey popout) is the extension's own
    /// Chromium window attached over the popup host's view as a child window, never in tree. Its presentation says so,
    /// so a focus grant takes the child-window path instead of waiting for an in-tree attach that never comes.
    @Test func anExtensionPopupWindowIsAChildWindowPage() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let openerHost = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let opener = CEFTab(id: .random(), profile: .default, host: openerHost, runtime: runtime)
        openerHost.add(opener)

        openerHost.adoptPopupWindow(window: 7, browser: 95, bounds: nil, opener: opener)

        let popupHost = try #require(runtime.hosts.values.first { $0.popupWindow == 7 })
        let popout = try #require(popupHost.tabs.first)
        #expect(popout.presentation == .childWindow, "the popout claims to be in tree: every grant waits for an attach that never comes")
        #expect(opener.presentation == .inTree)
    }
}
