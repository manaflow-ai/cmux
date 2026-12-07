import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// CMUX-1271 (Lawrence, 2026-12-04: "i open popup for bitwarden chrome extension and click outside, and it fails to
/// close"). Chrome closes an extension's action popup when its anchor, the page's Chromium window, becomes active again
/// (`ExtensionPopup::OnWidgetActivationChanged`): a press in the page did that while the page was a child window of its
/// own. With in-tree pages the page's Chromium window is headless and never becomes key or active (the fork's one-window
/// patch, cef 46a061b9; in cmux by #47146 and on by default since #72530), so nothing closed the popup. cmux closes it on
/// a press outside it: in the page, in cmux's own chrome, in another window. A press in the popup itself (one of
/// Chromium's windows) or on its own toolbar button (whose action toggles the popup) leaves it open.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesHeld) struct CEFExtensionPopupDismissalTests {
    nonisolated enum Spy {
        nonisolated(unsafe) static var hidden: [String] = []
        nonisolated(unsafe) static var ran: [String] = []
        nonisolated(unsafe) static weak var closeTabOnRun: CEFTab?
    }

    /// A runtime whose fork runs an action with a popup (`cmux_shim_ext_action_run` 1) and records each popup it is
    /// asked to hide.
    static func runtime() throws -> (CEFRuntime, URL) {
        Spy.hidden = []
        Spy.ran = []
        Spy.closeTabOnRun = nil
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let run: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { _, id, _, _ in
            Spy.ran.append(id.map { String(cString: $0) } ?? "")
            if let tab = Spy.closeTabOnRun { MainActor.assumeIsolated { tab.extensionPopupClosed() } }
            return 1
        }
        let hide: @convention(c) (Int32, UnsafePointer<CChar>?) -> Void = { _, id in Spy.hidden.append(id.map { String(cString: $0) } ?? "") }
        let nothing: @convention(c) () -> Int = { 0 }
        let shim = try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_ext_action_run": unsafeBitCast(run, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_ext_action_hide_popup": unsafeBitCast(hide, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-ext-popup-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: shim, storage: CEFProfileStorage(root: root))
        FocusSpyShim.runtimes.append(runtime) // tabs hold their runtime unowned
        return (runtime, root)
    }

    /// A shown tab whose browser Chromium made, with one extension action that has a popup.
    static func tab(_ runtime: CEFRuntime, in window: NSWindow) throws -> CEFTab {
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.contentView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        host.add(tab)
        host.ensureCreated(tab)
        let request = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: 71, request: request, window: 1))
        try #require(tab.browserID == 71)
        try #require(window.contentView).addSubview(tab.contentView)
        tab.extensionActions = [CEFExtensionAction(id: "vault", name: "Vault", title: "Vault", hasPopup: true)]
        return tab
    }

    /// Opens the action's popup as its toolbar button does.
    static func openPopup(_ tab: CEFTab) throws {
        tab.runExtensionAction("vault", anchor: CGRect(x: 500, y: 0, width: 28, height: 28))
        try #require(Spy.ran == ["vault"] && tab.openExtensionPopup == "vault", "the action's popup did not open: the test proves nothing")
    }

    /// The failing order: the popup is open and the person presses in the page under it. The popup closes (the fork is
    /// told to hide it), and the press monitor goes away with the last open popup.
    @Test func aPressInThePageClosesTheActionPopup() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let tab = try Self.tab(runtime, in: window)
        try Self.openPopup(tab)
        #expect(runtime.extensionPopupDismissal.isMonitoring, "an open popup has no press monitor")

        runtime.extensionPopupDismissal.pressed(window: window, hit: tab.contentView)

        #expect(Spy.hidden == ["vault"], "a press in the page left the extension's popup open")
        #expect(tab.openExtensionPopup == nil)
        #expect(!runtime.extensionPopupDismissal.isMonitoring, "the press monitor outlived the last open popup")
    }

    /// A press in cmux's own chrome (a sidebar row, another pane: any view of a cmux window) closes it too, and so does
    /// a press in another cmux window.
    @Test func aPressInCmuxChromeOrAnotherWindowClosesIt() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: true)
        defer { window.closeAfterTest(); other.closeAfterTest() }
        let tab = try Self.tab(runtime, in: window)
        let sidebar = NSView(frame: NSRect(x: 0, y: 300, width: 600, height: 40))
        try #require(window.contentView).addSubview(sidebar)

        try Self.openPopup(tab)
        runtime.extensionPopupDismissal.pressed(window: window, hit: sidebar)
        #expect(Spy.hidden == ["vault"], "a press in cmux's chrome left the popup open")

        Spy.ran = []
        try Self.openPopup(tab)
        runtime.extensionPopupDismissal.pressed(window: other, hit: other.contentView)
        #expect(Spy.hidden == ["vault", "vault"], "a press in another cmux window left the popup open")
    }

    /// A press in the popup itself (one of Chromium's windows: the popup, its menus) and a press on an extension's
    /// toolbar button leave it open: the person uses the popup, or the button's own action toggles it.
    @Test func aPressInThePopupOrOnAToolbarButtonLeavesItOpen() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        let popup = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest(); popup.closeAfterTest() }
        runtime.extensionPopupDismissal = CEFExtensionPopupDismissal(isChromiumWidget: { $0 === popup })
        let tab = try Self.tab(runtime, in: window)
        let button = ExtensionActionButton(actionID: "vault")
        let icon = NSView()
        button.addSubview(icon)
        try #require(window.contentView).addSubview(button)
        try Self.openPopup(tab)

        runtime.extensionPopupDismissal.pressed(window: popup, hit: popup.contentView)
        runtime.extensionPopupDismissal.pressed(window: window, hit: icon)

        #expect(Spy.hidden.isEmpty, "a press inside the popup or on the toolbar button closed it: \(Spy.hidden)")
        #expect(tab.openExtensionPopup == "vault")
        #expect(runtime.extensionPopupDismissal.isMonitoring)
    }

    /// A press on another extension's button is outside the open popup: it closes, and that extension's own popup
    /// replaces it, as in Chrome. Before, every toolbar button was exempt, and the first popup stayed open, no longer
    /// tracked once the second one opened.
    @Test func aPressOnAnotherExtensionsButtonClosesTheOpenPopup() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let tab = try Self.tab(runtime, in: window)
        let other = ExtensionActionButton(actionID: "notes")
        try #require(window.contentView).addSubview(other)
        try Self.openPopup(tab)

        runtime.extensionPopupDismissal.pressed(window: window, hit: other)

        #expect(Spy.hidden == ["vault"], "a press on another extension's button left the open popup on screen")
        #expect(tab.openExtensionPopup == nil)
        #expect(!runtime.extensionPopupDismissal.isMonitoring)
    }

    /// The browser closes while its action popup is open: the popup goes with it, and so do its state and the press
    /// monitor. Before, the tab kept its open popup and every later press in the app ran the monitor.
    @Test func aBrowserThatClosesWithItsPopupOpenEndsThePressMonitor() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let tab = try Self.tab(runtime, in: window)
        try Self.openPopup(tab)

        tab.browserDidClose(closesTab: false)

        #expect(tab.openExtensionPopup == nil)
        #expect(!runtime.extensionPopupDismissal.isMonitoring, "the press monitor outlived the browser")
    }

    /// Re-clicking the open extension's toolbar button toggles it closed inside Chromium (synchronously firing
    /// `extensionPopupClosed()`) while `extActionRun` still returns 1; Swift must not re-arm stale state or monitor.
    /// If `extensionPopupClosed()` did NOT fire (stale `openExtensionPopup` reopening a fresh popup), monitoring stays armed.
    @Test func togglingTheOpenExtensionButtonClosedDoesNotRearmMonitor() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root); Spy.closeTabOnRun = nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let tab = try Self.tab(runtime, in: window)
        try Self.openPopup(tab)

        // Real toggle-close path: Chromium synchronously invokes extensionPopupClosed(), then extActionRun returns 1.
        Spy.closeTabOnRun = tab
        tab.runExtensionAction("vault", anchor: CGRect(x: 500, y: 0, width: 28, height: 28))
        #expect(tab.openExtensionPopup == nil, "self-toggle re-armed stale openExtensionPopup")
        #expect(!runtime.extensionPopupDismissal.isMonitoring, "self-toggle left the press monitor active")

        // Stale-state reopen path: extActionRun opens a new popup without emitting extensionPopupClosed().
        Spy.closeTabOnRun = nil
        Spy.ran = []
        try Self.openPopup(tab)
        tab.runExtensionAction("vault", anchor: CGRect(x: 500, y: 0, width: 28, height: 28))
        #expect(tab.openExtensionPopup == "vault", "stale state must not invert toggle phase on reopen")
        #expect(runtime.extensionPopupDismissal.isMonitoring)
    }

    /// Right-clicking the open popup's button, left-clicking the same extension in another window, or app deactivation
    /// all dismiss the open popup and stop monitoring.
    @Test func rightPressOtherWindowButtonAndAppResignCloseThePopup() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 340), styleMask: .titled, backing: .buffered, defer: true)
        defer { window.closeAfterTest(); other.closeAfterTest() }
        let tab = try Self.tab(runtime, in: window)
        let buttonHere = ExtensionActionButton(actionID: "vault")
        let buttonThere = ExtensionActionButton(actionID: "vault")
        try #require(window.contentView).addSubview(buttonHere)
        try #require(other.contentView).addSubview(buttonThere)

        try Self.openPopup(tab)
        runtime.extensionPopupDismissal.pressed(window: window, hit: buttonHere, isLeftPress: false)
        #expect(Spy.hidden == ["vault"], "right press on the open button left the popup open")

        Spy.ran = []
        try Self.openPopup(tab)
        runtime.extensionPopupDismissal.pressed(window: other, hit: buttonThere, isLeftPress: true)
        #expect(Spy.hidden == ["vault", "vault"], "clicking same extension in another window left the popup open")

        Spy.ran = []
        try Self.openPopup(tab)
        let pressesBeforeResign = runtime.extensionPopupDismissal.closedByPress
        runtime.extensionPopupDismissal.dismissAll()
        #expect(Spy.hidden == ["vault", "vault", "vault"], "app deactivation left the popup open")
        #expect(runtime.extensionPopupDismissal.closedByPress == pressesBeforeResign, "app deactivation must not inflate closedByPress")
        #expect(!runtime.extensionPopupDismissal.isMonitoring)
    }

    /// CMUX-1474: undocked DevTools panel must not fade out on close (`orderOutWithChildren` and `close`).
    @Test func devToolsWindowDisablesCloseAnimationAndOrdersOutChildWindows() {
        let window = CEFDevToolsWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        #expect(window.animationBehavior == .none)
        let child = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        child.isReleasedWhenClosed = false
        child.animationBehavior = .documentWindow
        window.addChildWindow(child, ordered: .above)
        window.orderOutWithChildren()
        #expect(window.animationBehavior == .none)
        #expect(child.animationBehavior == .none)
        #expect(!child.isVisible)
        window.close()
        child.close()
    }
}
