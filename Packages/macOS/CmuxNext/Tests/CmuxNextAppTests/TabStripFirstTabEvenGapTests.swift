import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextSettings
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import CmuxNextDesignTestSupport
import Testing

/// Lawrence 2026-11-17, on a pinned image tab at the start of a pane's strip (Compact): "ensure top and left padding are
/// the same here". The first pill sat a fixed 4 pt from the strip's leading edge at every density (Lucas 2026-11-15)
/// while its top gap is the density's row gap (2.5 pt at Compact, 3 at Default), so the tab rested off-center in the
/// pane card's rounded corner. The end gap is now the pill's own top gap, on the screen's pixel grid: the same left and
/// top to the pixel at 1x and 2x, in every chrome style and density, and the + button keeps that one gap after the last
/// tab.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct TabStripFirstTabEvenGapTests {
    private func load(_ style: ChromeStyle?, density: Density) {
        MainPaneGutterSuites.pinsCornerFlushOff(style != nil)
        let appearance: JSONValue = style.map { .object(["chromeStyle": .string($0.rawValue)]) } ?? .object([:])
        let snapshot = CmuxConfigSnapshot.parse(.object(["appearance": appearance]), validDensities: SettingsApplier.validDensities,
                                                validMetrics: SettingsApplier.validMetrics)
        _ = SettingsApplier(registry: ActionRegistry.standard()).apply(snapshot)
        DesignSettings.shared.density = density
    }

    nonisolated static let variants: [(ChromeStyle, Density)] = ChromeStyle.allCases.flatMap { style in Density.allCases.map { (style, $0) } }

    @Test(arguments: variants)
    func theFirstTabIsAsFarFromTheStripsLeadingEdgeAsFromItsTop(style: ChromeStyle, density: Density) throws {
        let saved = DesignSettingsHeld.Snapshot.take()
        defer { load(nil, density: .compact); saved.restore() }
        load(style, density: density)
        // A pinned first tab (icon only) and the selected tab after it, as in the person's strip.
        let tabs = (0..<3).map { TabItem(id: TabID("tab\($0)"), title: "Tab \($0)", isPinned: $0 == 0) }
        let model = TabStripModel(tabs: tabs, selectedID: TabID("tab1"))
        let strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        let size = CGSize(width: 700, height: 200)
        // 2x whatever the display: a fleet runner's is 1x, where the strip's half-point geometry snaps to whole points.
        let window = TwoXWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scale = window.backingScaleFactor
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: scale)
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = host
        strip.frame = NSRect(x: 0, y: size.height - stripHeight, width: size.width, height: stripHeight)
        host.addSubview(strip)
        strip.layoutSubtreeIfNeeded()
        let pill = strip.convert(try #require(strip.firstTabPillFrame), to: nil)
        let edges = strip.convert(strip.bounds, to: nil)
        let left = pill.minX - edges.minX
        let top = edges.maxY - pill.maxY
        #expect(abs(left - top) <= 0.01, "\(style) \(density) @\(scale)x: the first tab is \(left) pt from the left, \(top) pt from the top")
        // Both on the pixel grid: a half-point gap at 1x would blur the pill's edge.
        #expect(abs((left * scale).rounded() - left * scale) <= 0.01, "\(style) \(density) @\(scale)x: left gap \(left) is off the pixel grid")
    }

    @Test(arguments: DensityPreset.allCases)
    func flatFirstTabMatchesTopAndBottomFromSidebarBorderAtEveryDensity(preset: DensityPreset) throws {
        MainPaneGutterSuites.pinsCornerFlushOff(true)
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.chromeStyle, design.tabBarPosition, design.titlebar, design.sidebarBorder, design.sidebarSide)
        defer {
            MainPaneGutterSuites.pinsCornerFlushOff(false)
            (design.densityTokens, design.chromeStyle, design.tabBarPosition, design.titlebar, design.sidebarBorder, design.sidebarSide) = saved
        }
        (design.chromeStyle, design.densityTokens, design.tabBarPosition, design.titlebar, design.sidebarBorder, design.sidebarSide) =
            (.flat, preset.tokens, .top, .minimal, SidebarBorder(shows: true), .left)
        _ = NSApplication.shared
        let window = TwoXWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 260),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true; window.isReleasedWhenClosed = false
        defer { window.close() }
        let sidebar = SidebarContainerView(model: SidebarModel()), root = WindowRootView(sidebar: sidebar)
        window.contentView = root; root.layoutSubtreeIfNeeded()
        let stripHeight = PaneChromeMetrics.current.resolvedStripHeight(scale: window.backingScaleFactor)
        let strip = TabStripView(model: TabStripModel(tabs: [TabItem(id: TabID("a"), title: "zsh"), TabItem(id: TabID("b"), title: "Google")], selectedID: TabID("a")))
        strip.dragsWindowFromEmptySpace = false
        let host = NSView(frame: root.contentHost.bounds); host.autoresizingMask = [.width, .height]
        strip.frame = NSRect(x: 0, y: host.bounds.height - stripHeight, width: host.bounds.width, height: stripHeight)
        strip.autoresizingMask = [.width, .minYMargin]; host.addSubview(strip)
        root.show(host); root.layoutSubtreeIfNeeded(); strip.layoutSubtreeIfNeeded()

        let line = sidebar.handle.convert(sidebar.handle.resolvedLineFrame, to: nil)
        let pill = strip.convert(try #require(strip.firstTabPillFrame), to: nil)
        let stripRect = strip.convert(strip.bounds, to: nil)
        let top = (root.bounds.maxY - WindowTitlebar.topRowRim(in: window)) - pill.maxY
        let bottom = pill.minY - stripRect.minY, leftFromBorder = pill.minX - line.maxX
        #expect(abs(leftFromBorder - top) <= 0.01 && abs(leftFromBorder - bottom) <= 0.01,
                "\(preset): left \(leftFromBorder) vs top \(top) / bottom \(bottom)")

        design.sidebarBorder = SidebarBorder(shows: false)
        strip.updateWindowControlsAvoidance(); strip.layoutSubtreeIfNeeded()
        let borderlessLeft = strip.convert(try #require(strip.firstTabPillFrame), to: nil).minX - strip.convert(strip.bounds, to: nil).minX
        #expect(abs(borderlessLeft - top) <= 0.01, "\(preset): borderless left \(borderlessLeft) vs \(top)")

        design.sidebarBorder = SidebarBorder(shows: true)
        root.sidebarSide = .right; root.layoutSubtreeIfNeeded()
        let filled = TabStripView(model: TabStripModel(tabs: (0..<12).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }, selectedID: TabID("t0")))
        filled.dragsWindowFromEmptySpace = false; filled.frame = strip.frame; host.addSubview(filled); filled.layoutSubtreeIfNeeded()
        let rightLine = sidebar.handle.convert(sidebar.handle.resolvedLineFrame(restingWidth: Metrics.sidebarBorderWidth), to: nil)
        let rightFromBorder = rightLine.minX - filled.convert(filled.newTabButton.frame, to: nil).maxX
        #expect(abs(rightFromBorder - top) <= 0.01, "\(preset): right from border \(rightFromBorder) vs top \(top)")
    }
}
