import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Each step of a window or divider drag lays out every browser pane's chrome at its new width: the toolbar's collapse
/// (`BrowserChromeView.applyToolbarLayout`), the buttons' widths and the address bar all read `OmnibarMetrics.current`,
/// many times a step. Built from the design tokens at each read, it was about a quarter of the chrome's time in a fast
/// divider sweep (2026-11-28 sample: `OmnibarMetrics.init` and `DensityPreset.tokens` under `toolbarMetrics` and
/// `BrowserToolbarButtonsView.width`). It changes only with the density, the size overrides and the tunables, none of
/// which a resize touches, so a resize step builds it no more.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarMetricsResizeStepTests {
    /// Lets the main queue run, so the observation loops render and a change's settling turn ends (`TokenMemo`).
    private func settle() async {
        for _ in 0..<8 { await Task.yield() }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @Test func aWindowResizeStepBuildsNoOmnibarMetrics() async throws {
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

        // A sweep in and back out, 8 pt a step (a fast drag at 120 Hz), through the toolbar's collapse levels: real
        // layout work at every step, not a width the chrome ignores.
        let widths = Array(stride(from: 1000, through: 360, by: -8)) + Array(stride(from: 368, through: 1000, by: 8))
        let appearance = OmnibarGlassAppearance.shared, before = appearance.metricsBuilds
        var levels = Set<Int>()
        for width in widths {
            window.setContentSize(NSSize(width: CGFloat(width), height: 600))
            window.layoutIfNeeded()
            levels.insert(chrome.toolbarButtons.collapse)
        }
        let builds = appearance.metricsBuilds - before
        try #require(chrome.frame.width == 1000, "SETUP: the window's steps did not resize the chrome")
        try #require(levels.count >= 2, "SETUP: the sweep never changed the toolbar's collapse (levels \(levels.sorted()))")
        print("OMNIBAR-METRICS case=window-sweep steps=\(widths.count) builds=\(builds) per_step=\(String(format: "%.1f", Double(builds) / Double(widths.count)))")
        #expect(builds == 0, "\(widths.count) resize steps built the omnibar's metrics \(builds) times (\(String(format: "%.1f", Double(builds) / Double(widths.count))) a step)")
    }

    /// The kept metrics still follow a size override (cmux.json's `browser.omnibar`): the next step's layout reads the
    /// new bar height.
    @Test func aSizeOverrideReachesTheNextResizeStep() async throws {
        let appearance = OmnibarGlassAppearance.shared
        let original = (appearance.height, appearance.fontSize)
        defer { appearance.applySize(height: original.0, fontSize: original.1) }
        await settle()
        let before = OmnibarMetrics.current
        appearance.applySize(height: before.barHeight + 6, fontSize: original.1)
        await settle()
        #expect(OmnibarMetrics.current.barHeight == before.barHeight + 6, "a size override was not read after it changed")
        appearance.applySize(height: original.0, fontSize: original.1)
        await settle()
        #expect(OmnibarMetrics.current == before, "the metrics did not return when the override was removed")
    }
}
