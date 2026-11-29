import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Each step of a window or divider drag gives every browser pane's chrome a new width. The chrome resolved its
/// toolbar's collapse for it twice a step: in its frame change (`setFrameSize`) and again at the start of the layout
/// that frame change asks for, at the same width (each a pass over the buttons' widths at three collapse levels and
/// the toolbar's metrics). A step resolves it once now, in the layout, before Auto Layout places the buttons.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserToolbarResizeStepTests {
    private func settle() async {
        for _ in 0..<8 { await Task.yield() }
    }

    @Test func aResizeStepResolvesTheToolbarOnce() async throws {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        tab.showsExtensionToolbar = true
        let chrome = BrowserChromeView(tab: tab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = chrome
        defer {
            window.close()
            BrowserPageRetirement(tab: tab, chrome: chrome).retire()
        }
        window.layoutIfNeeded()
        await settle()
        window.layoutIfNeeded()

        // A sweep in and back out, 8 pt a step, through the toolbar's collapse levels.
        let widths = Array(stride(from: 1000, through: 360, by: -8)) + Array(stride(from: 368, through: 1000, by: 8))
        var levels = Set<Int>(), extra: [Int: Int] = [:]
        for width in widths {
            let before = chrome.toolbarLayoutResolves
            window.setContentSize(NSSize(width: CGFloat(width), height: 600))
            window.layoutIfNeeded()
            levels.insert(chrome.toolbarButtons.collapse)
            let resolves = chrome.toolbarLayoutResolves - before
            if resolves != 1 { extra[width] = resolves }
        }
        try #require(chrome.frame.width == 1000, "SETUP: the window's steps did not resize the chrome")
        try #require(levels.count >= 2, "SETUP: the sweep never changed the toolbar's collapse (levels \(levels.sorted()))")
        let worst = extra.values.max() ?? 1
        print("TOOLBAR-RESOLVES case=window-sweep steps=\(widths.count) off_steps=\(extra.count) worst=\(worst)")
        #expect(extra.isEmpty, "\(extra.count) of \(widths.count) resize steps resolved the toolbar's collapse other than once (up to \(worst) times)")
    }

    /// Resolved once, it still collapses and expands with the width: at each step of a sweep the resized chrome's
    /// toolbar is the one a chrome made at that width lays out (the same buttons collapsed, Forward shown or not, the
    /// same frames).
    @Test func aSweptToolbarMatchesOneMadeAtEachWidth() async throws {
        func chromeInWindow(width: CGFloat) -> (BrowserChromeView, NSWindow, MockBrowserTab) {
            let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
            tab.showsExtensionToolbar = true
            let chrome = BrowserChromeView(tab: tab)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = chrome
            window.layoutIfNeeded()
            return (chrome, window, tab)
        }
        func shape(_ chrome: BrowserChromeView) -> String {
            let report = chrome.toolbarReport
            let frames = report.frames.sorted { $0.key < $1.key }.map { "\($0.key)=\(Int($0.value.minX.rounded())),\(Int($0.value.width.rounded()))" }
            return "collapse=\(chrome.toolbarButtons.collapse) forward=\(report.showsForward) \(frames.joined(separator: " "))"
        }
        let (swept, window, tab) = chromeInWindow(width: 1000)
        defer {
            window.close()
            BrowserPageRetirement(tab: tab, chrome: swept).retire()
        }
        await settle()
        window.layoutIfNeeded()
        var mismatches: [String] = []
        for width in Array(stride(from: 1000, through: 360, by: -40)) + Array(stride(from: 400, through: 1000, by: 40)) {
            window.setContentSize(NSSize(width: CGFloat(width), height: 600))
            window.layoutIfNeeded()
            let (fresh, freshWindow, freshTab) = chromeInWindow(width: CGFloat(width))
            await settle()
            freshWindow.layoutIfNeeded()
            if shape(swept) != shape(fresh) { mismatches.append("\(width): swept \(shape(swept)) | made \(shape(fresh))") }
            freshWindow.close()
            BrowserPageRetirement(tab: freshTab, chrome: fresh).retire()
        }
        #expect(mismatches.isEmpty, "the swept toolbar differs from one made at that width: \(mismatches.prefix(3))")
    }
}
