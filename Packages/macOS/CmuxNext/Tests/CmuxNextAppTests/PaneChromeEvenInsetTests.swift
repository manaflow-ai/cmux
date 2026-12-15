import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import CmuxNextDesignTestSupport
import Testing

/// The first tab sits as far in from the pane's leading edge as from its top edge, so it rests
/// evenly in the rounded corner (Lawrence 2026-10-19, on Floating Panes: "the first tab, we need
/// the same padding on the end and top. Think of all the other window variants and apply the same
/// thing"). Both gaps are measured from the edge the eye reads: under Floating Panes the pane
/// card's own edges, elsewhere the pane cell's edges. One exception keeps the 2026-10-01 rule:
/// where each pane is outlined (Panes, Card Outlined), the first tab starts on the outline's left
/// line, the line drawn right under it. The trailing "…" sits on the pane's one trailing control
/// column, above the browser toolbar's ⋮ (9d31a6eb78b, Lawrence msg 19627: "the three vertical dots,
/// there are 2 of them, and they are different sizes"), not at its top gap from the edge.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct PaneChromeEvenInsetTests {
    private func load(_ style: ChromeStyle?, density: Density) {
        // These sweeps check the tab pill's geometry in every style; the flush corner, the default over
        // flat and default chrome, has its own (`CornerFlushTests`).
        MainPaneGutterSuites.pinsCornerFlushOff(style != nil)
        let appearance: JSONValue = style.map { .object(["chromeStyle": .string($0.rawValue)]) } ?? .object([:])
        let snapshot = CmuxConfigSnapshot.parse(.object(["appearance": appearance]), validDensities: SettingsApplier.validDensities,
                                                validMetrics: SettingsApplier.validMetrics)
        _ = SettingsApplier(registry: ActionRegistry.standard()).apply(snapshot)
        DesignSettings.shared.density = density
    }

    private func reset() {
        load(nil, density: .compact)
    }

    private func window(_ size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func topLeft(_ rect: CGRect, in view: NSView, window: NSWindow) -> CGRect {
        let inWindow = view.convert(rect, to: nil)
        let height = window.contentView?.bounds.height ?? window.frame.height
        return CGRect(x: inWindow.minX, y: height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
    }

    nonisolated static let variants: [(ChromeStyle, Density)] = ChromeStyle.allCases.flatMap { style in Density.allCases.map { (style, $0) } }

    @Test(arguments: variants)
    func theFirstTabKeepsTheStripsEndGap(style: ChromeStyle, density: Density) throws {
        let saved = DesignSettingsHeld.Snapshot.take()
        defer { reset(); saved.restore() }
        load(style, density: density)
        let model = TabStripModel(tabs: (0..<2).map { TabItem(id: TabID("tab\($0)"), title: "Tab \($0)") }, selectedID: TabID("tab0"))
        let strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        let size = CGSize(width: 700, height: 200)
        let window = window(size)
        defer { window.close() }
        let scale = window.backingScaleFactor
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: scale)
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = host
        let padding = Metrics.panePadding
        strip.frame = NSRect(x: padding, y: size.height - padding - stripHeight, width: size.width - 2 * padding, height: stripHeight)
        host.addSubview(strip)
        strip.layoutSubtreeIfNeeded()
        let pill = topLeft(try #require(strip.firstTabPillFrame), in: strip, window: window)
        let stripRect = topLeft(strip.bounds, in: strip, window: window)
        // Lucas 2026-11-15: one gap before the first tab at every density and in every style (`Metrics.tabStripEndGap`),
        // outlined panes and the flush corner too.
        let leading = pill.minX - stripRect.minX
        #expect(abs(leading - TabStripMetrics().endGap(scale: scale)) <= 0.01, "\(style) \(density): \(leading) pt before the first tab")
    }

    @Test(arguments: Density.allCases)
    func theTrailingButtonSitsOnThePanesTrailingControlColumn(density: Density) throws {
        let saved = DesignSettingsHeld.Snapshot.take()
        defer { reset(); saved.restore() }
        load(.shell, density: density)
        let toolbar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 120, height: PaneChromeMetrics.current.resolvedStripHeight(scale: 2)))
        toolbar.show([PaneToolbarItem(id: "splitRight", title: "Split Right", symbol: "rectangle.split.2x1", shortcut: nil)])
        toolbar.layoutSubtreeIfNeeded()
        // The trailing slot (a pin, or a zoomed pane's Exit Zoom), at rest and throughout the hover fade.
        let last = try #require(toolbar.buttons.last).frame
        let center = toolbar.bounds.maxX - last.midX
        #expect(last.minY > 0)
        #expect(abs(center - Metrics.paneTrailingControlCenter) <= 0.01,
                "\(density): the trailing button centered \(center) pt from the trailing edge, the column is \(Metrics.paneTrailingControlCenter) pt")
    }
}
