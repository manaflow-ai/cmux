import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextTabs
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Testing

/// Lucas 2026-11-15: the omnibar's editing ring draws outside the bar, whole, while the bar sits one tab gap under the
/// tabs (the gap from the tab to the bar is the gap above the tab). The pane's content area clips at the toolbar's
/// top edge, so the ring lives in the pane's own layer above that clip: a real pane (a container, its clipping
/// content area, the browser chrome in it) is laid out, the bar starts editing, and the ring must be in the pane's
/// layer, one ring width outside the bar on every side, with the bar flush at the toolbar's top.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarRingAboveClipTests {
    @Test(arguments: [DensityPreset.compact, .cozy, .comfortable, .spacious])
    func theRingIsWholeAboveTheContentClip(preset: DensityPreset) throws {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = preset.tokens
        _ = NSApplication.shared
        let size = NSSize(width: 900, height: 500)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        window.contentView = root
        // A pane is flipped (PaneContentView), its content area under its strip.
        let pane = FlippedRingTestPane(frame: root.bounds)
        pane.wantsLayer = true
        pane.autoresizingMask = [.width, .height]
        root.addSubview(pane)
        let area = PaneContentAreaView(frame: NSRect(x: 0, y: 40, width: size.width, height: size.height - 40))
        area.autoresizingMask = [.width, .height]
        pane.addSubview(area)
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        let chrome = BrowserChromeView(tab: tab)
        chrome.frame = area.bounds
        chrome.autoresizingMask = [.width, .height]
        area.addSubview(chrome)
        root.layoutSubtreeIfNeeded()
        let bar = chrome.addressBar
        bar.pill.state = .editing
        root.layoutSubtreeIfNeeded()
        bar.pill.layoutSubtreeIfNeeded()

        let width = Metrics.lineWidth(OmnibarStyle.ringWidth)
        // The ring stays on the bar after a vertical resize, which runs no layout of the bar's own (no window observer).
        for height in [size.height, size.height + 160] {
            window.setContentSize(NSSize(width: size.width, height: height))
            root.layoutSubtreeIfNeeded()
            let ring = bar.pill.debugRing
            #expect(ring.host === pane.layer, "\(preset): the ring is in \(String(describing: ring.host)), not the pane's layer")
            // The ring's layer frame is in the pane's (flipped) points: its layer shares its coordinates.
            let barInPane = pane.convert(bar.bounds, from: bar)
            let expected = barInPane.insetBy(dx: -width, dy: -width)
            #expect(abs(ring.frame.minX - expected.minX) <= 0.01 && abs(ring.frame.maxX - expected.maxX) <= 0.01
                    && abs(ring.frame.minY - expected.minY) <= 0.01 && abs(ring.frame.maxY - expected.maxY) <= 0.01,
                    "\(preset) at \(height): the ring is \(ring.frame), the bar \(barInPane)")
        }
        let barInWindow = bar.convert(bar.bounds, to: nil)
        // The bar starts at the toolbar's top edge: the tab gap above it is the strip's, as above the tabs.
        let areaTop = area.convert(area.bounds, to: nil).maxY
        #expect(abs(barInWindow.maxY - areaTop) <= 0.01, "\(preset): the bar's top is \(barInWindow.maxY), the toolbar's \(areaTop)")
        #expect(bar.pill.debugStyle["ring_width"] as? Double == Double(width))
    }

    /// A toolbar at the pane's bottom puts the bar on the content area's bottom edge (a borderless pane): the ring draws
    /// inside the bar there, whole, since that edge moves with a vertical resize that runs no layout of the bar's own.
    @Test(arguments: [DensityPreset.compact, .cozy, .comfortable, .spacious])
    func aBarOnTheBottomEdgeKeepsItsRingWhole(preset: DensityPreset) throws {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = preset.tokens
        _ = NSApplication.shared
        let size = NSSize(width: 900, height: 500)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        window.contentView = root
        let pane = FlippedRingTestPane(frame: root.bounds)
        pane.wantsLayer = true
        pane.autoresizingMask = [.width, .height]
        root.addSubview(pane)
        let area = PaneContentAreaView(frame: NSRect(x: 0, y: 40, width: size.width, height: size.height - 40))
        area.autoresizingMask = [.width, .height]
        pane.addSubview(area)
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        let chrome = BrowserChromeView(tab: tab)
        chrome.frame = area.bounds
        chrome.autoresizingMask = [.width, .height]
        chrome.toolbarPosition = .bottom
        area.addSubview(chrome)
        root.layoutSubtreeIfNeeded()
        let bar = chrome.addressBar
        bar.pill.state = .editing
        root.layoutSubtreeIfNeeded()
        bar.pill.layoutSubtreeIfNeeded()

        let ring = bar.pill.debugRing
        let hostView: NSView = ring.host === pane.layer ? pane : bar.pill
        let ringInArea = area.convert(ring.frame, from: hostView)
        #expect(ring.host !== pane.layer, "\(preset): a bottom bar's ring is in the pane's layer, which a vertical resize leaves behind")
        #expect(ringInArea.minX >= area.bounds.minX - 0.01 && ringInArea.maxX <= area.bounds.maxX + 0.01
                && ringInArea.minY >= area.bounds.minY - 0.01 && ringInArea.maxY <= area.bounds.maxY + 0.01,
                "\(preset): the ring \(ringInArea) leaves the content area \(area.bounds), which clips it")
        #expect(bar.pill.debugStyle["ring_width"] as? Double == Double(Metrics.lineWidth(OmnibarStyle.ringWidth)))
    }
}

// One gap above the tabs, between the tabs and the omnibar, and between the omnibar and the page (Lucas 2026-11-15,
// Lawrence 2026-11-30): `TabBarEvenGapTests`.

/// A pane as the app makes it (PaneContentView): flipped.
private final class FlippedRingTestPane: NSView {
    override var isFlipped: Bool { true }
}
