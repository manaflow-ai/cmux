import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextDesignTestSupport
import Testing

/// Lawrence 2026-10-20: the narrowest a tab gets is the room for its favicon and its close button,
/// worked out from the parts (not a flat number), and Settings > Tabs > Minimum Tab Width still
/// overrides it. A crowded strip's tabs sit at that width; a hovered one shows its favicon and its x
/// whole, and the x's click target (Apple's 20 x 20 pt macOS minimum) never covers the favicon.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct TabMinimumWidthTests {
    private struct Harness {
        let window: NSWindow
        let strip: TabStripView
        let selected: TabID

        init(count: Int = 60, width: CGFloat = 1600) {
            let tabs = (0..<count).map { TabItem(id: TabID("tab\($0)"), title: "Tab number \($0) with a long title") }
            selected = TabID("tab\(count - 1)")
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: selected))
            strip.dragsWindowFromEmptySpace = false
            strip.frame = NSRect(x: 0, y: 0, width: width, height: TabStripView.preferredHeight)
            window.contentView = strip
            settle()
        }

        func settle() {
            strip.layoutSubtreeIfNeeded()
            strip.layoutSubtreeIfNeeded()
        }

        func refresh() {
            strip.applyTokens(animated: false)
            settle()
        }
    }

    /// The slot that holds the favicon and the x side by side: both pill insets, the leading inset,
    /// the favicon, the favicon-to-x gap, the x and its trailing inset.
    private func faviconAndCloseWidth(_ m: TabStripMetrics) -> CGFloat {
        2 * m.tabBackgroundInset + m.contentLeadingInset + m.iconSize + m.titleCloseSpacing + m.closeButtonSize + m.contentTrailingInset
    }

    @Test func theDefaultMinimumIsTheFaviconCloseAndCrowdedTitleWidth() {
        DesignSettings.shared.tabOverflow = .shrink
        DesignSettings.shared.setOverride(.tabMinInactiveWidth, nil)
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let m = harness.strip.metrics
        // Lawrence msg 19596: plus a few title characters, so a crowded tab never reads as "…".
        let expected = faviconAndCloseWidth(m) + m.crowdedTitleRoom
        #expect(m.minInactiveTabWidth == expected, "minimum \(m.minInactiveTabWidth), favicon + title + x need \(expected)")
        #expect(m.crowdedMinimumWidth == expected)
        #expect(m.faviconCloseWidth == faviconAndCloseWidth(m))
        let unselected = harness.strip.result.slots.filter { $0.id != harness.selected }.map(\.width)
        #expect(unselected.allSatisfy { $0 == m.minInactiveTabWidth }, "\(Set(unselected))")
    }

    @Test func aHoveredTabAtTheMinimumShowsItsFaviconAndItsCloseButtonWhole() throws {
        DesignSettings.shared.tabOverflow = .shrink
        DesignSettings.shared.setOverride(.tabMinInactiveWidth, nil)
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let m = harness.strip.metrics
        let cell = try #require(harness.strip.cells[TabID("tab3")])
        // Helium's shares are half points (Compact's x is 4.5 pt from the tab's end); the slot is laid out on whole points.
        #expect(abs(cell.frame.width - m.minInactiveTabWidth) <= 0.5, "tab3 is \(cell.frame.width) wide")
        cell.isHovered = true
        #expect(cell.visibility.showsIcon && cell.visibility.showsClose, "\(cell.visibility)")
        let close = try #require(cell.closeButtonRect, "a hovered tab at the minimum has no x")
        let pill = m.pillFrame(slotWidth: cell.frame.width, height: cell.frame.height)
        let icon = CGRect(x: cell.iconLayer.position.x - cell.iconLayer.bounds.width / 2, y: 0,
                          width: cell.iconLayer.bounds.width, height: cell.frame.height)
        #expect(cell.iconLayer.opacity == 1)
        #expect(icon.minX >= pill.minX && icon.width == m.iconSize, "favicon \(icon) in pill \(pill)")
        // The x's click target (TabStripView.isInCloseButton): the drawn button grown to at least 20 pt.
        let target = m.closeHitRect(close)
        #expect(target.width >= 20, "close target \(target.width) pt, under Apple's 20 pt macOS minimum")
        #expect(target.maxX <= cell.bounds.maxX + 0.01, "close target \(target) leaves its tab's slot \(cell.bounds)")
        #expect(target.minX >= icon.maxX - 0.01, "close target \(target) covers the favicon \(icon)")
    }

    /// Leo 2026-11-27 (ask-3729c9c563): "why dont your tabs have any names/letters showing up?" The x or a status mark
    /// takes the trailing slot, so the room left must still pass the 3-character floor that hides a sliver. At every
    /// density: a flat 32 pt room left Comfortable's hovered tab 24.5 pt under a 26 pt floor, and its title went blank
    /// on hover (Lucas 2026-12-03).
    @Test(arguments: DensityPreset.allCases)
    func aHoveredTabAtTheMinimumKeepsRoomForThreeTitleCharacters(_ preset: DensityPreset) throws {
        let design = DesignSettings.shared
        let before = design.densityTokens
        design.densityTokens = preset.tokens
        defer { design.densityTokens = before }
        design.tabOverflow = .shrink
        design.setOverride(.tabMinInactiveWidth, nil)
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let m = harness.strip.metrics
        let titleX = m.tabBackgroundInset + m.contentLeadingInset + m.iconSize + m.iconTitleSpacing
        let closeX = m.minInactiveTabWidth - m.tabBackgroundInset - m.contentTrailingInset - m.closeButtonSize
        let room = closeX - m.titleCloseSpacing - titleX
        let floor = max(m.titleMinVisibleWidth, ceil(Typography.tabTitle.pointSize * 0.55 * 3))
        #expect(room >= floor, "\(preset): \(room) pt of title beside the x, the floor is \(floor)")
        // The real cell: hovered at the minimum, it shows its x (Default and roomier: the reported case) and keeps its title.
        let cell = try #require(harness.strip.cells[TabID("tab3")])
        cell.isHovered = true
        if preset.scaleFactor >= 1 { #expect(cell.visibility.showsClose, "\(preset): \(cell.visibility)") }
        #expect(cell.titleLayer.opacity == 1, "\(preset): a hovered tab at the minimum hid its title")
    }

    @Test func minimumTabWidthSettingOverridesTheDefault() {
        DesignSettings.shared.tabOverflow = .shrink
        defer { DesignSettings.shared.setOverride(.tabMinInactiveWidth, nil) }
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        for value: CGFloat in [72, 36] {
            DesignSettings.shared.setOverride(.tabMinInactiveWidth, value)
            harness.refresh()
            let m = harness.strip.metrics
            #expect(m.minInactiveTabWidth == value, "set \(value), got \(m.minInactiveTabWidth)")
            let unselected = harness.strip.result.slots.filter { $0.id != harness.selected }.map(\.width)
            #expect(unselected.allSatisfy { $0 == value }, "\(Set(unselected))")
        }
    }
}
