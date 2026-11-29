import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Lawrence 2026-10-28 ("home and pinned are not aligned", screenshot): Home's house glyph and label
/// started at other x positions than the pinned rows' pins and titles, and neither lined up with the
/// workspace rows below. Every row's leading glyph (Home's, a pin) sits in the one icon slot that starts
/// where a text-only row's title does, and a title after a leading glyph (Home's, a pinned row's, a workspace row with
/// an icon) starts at one text column: `SidebarStyle.leadingTextX`, the rule workspace rows already used.
@MainActor @Suite(.serialized, .closesItsWindows) struct HomePinnedRowAlignmentTests {
    nonisolated struct Case: CustomTestStringConvertible, Sendable {
        var density: SidebarDensity
        var minimal: SidebarMinimalMode
        var width: CGFloat
        /// `sidebar.textSize` (Lawrence msg 17752): Home and pinned rows stay on one column at every text size.
        var textSize: SidebarTextSize = .standard
        var testDescription: String { "\(density.rawValue)/minimal-\(minimal.rawValue)/\(Int(width))pt/text-\(textSize.rawValue)" }
    }

    nonisolated static let cases: [Case] = SidebarTextSize.allCases.flatMap { textSize in
        SidebarDensity.allCases.flatMap { density in
            [SidebarMinimalMode.off, .both].flatMap { minimal in
                [200, 260].map { Case(density: density, minimal: minimal, width: $0, textSize: textSize) }
            }
        }
    } + [Case(density: .compact, minimal: .off, width: 181, textSize: .larger)]

    static let home = LayoutItem(id: LayoutItemID("itm_align_home"), ref: .builtIn(.home))
    static let pinned = LayoutItem(id: LayoutItemID("itm_align_pin"), ref: .workspace("local:ws-align-pin"))
    static let loose = WorkspaceID("ws-align-loose"), icon = WorkspaceID("ws-align-icon")
    /// Device pixels at 2x: frames snap to half points.
    static let tolerance: CGFloat = 0.5

    static func at(_ c: Case, preset: DensityPreset, _ body: () throws -> Void) rethrows {
        try DensityTokens.$scoped.withValue(preset.tokens) {
            try SidebarGroupRailAlignmentTests.with(c.density, c.minimal, textSize: c.textSize, body)
        }
    }

    /// The list as the sidebar document draws it: the top block (Home), the Pinned block (one text-only pinned
    /// workspace), then a machine list with a text-only workspace and one with an icon.
    static func list(width: CGFloat) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list, items: [home])
        let pins = SidebarLayoutDocument.pinnedSection(items: [pinned])
        var pinInfo = SidebarItemInfo(title: "Cloud Chief rebuild", symbol: "textformat")
        pinInfo.textOnly = true
        pinInfo.workspace = WorkspaceID("ws-align-pin")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
            SidebarSection(kind: .custom(SidebarCustomSection(id: pins.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: loose, title: "cmux tools evals")),
                .workspace(SidebarWorkspace(id: icon, title: "Ship it", icon: .emoji("🚀"))),
            ]),
        ])
        let list = SidebarListView(model: model)
        var metrics = SidebarRegionMetrics.standard
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        list.blocks = SidebarListBlocks(sections: [top.id.rawValue: top, pins.id.rawValue: pins],
                                        infos: [home.id: .fallback(for: home), pinned.id: pinInfo], collapsed: [],
                                        look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 800))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        for region in list.blockRegions { region.itemViews.values.forEach { $0.layoutSubtreeIfNeeded(); $0.layout() } }
        return (list, window)
    }

    static func item(_ list: SidebarListView, _ id: LayoutItemID) throws -> SidebarItemRowView {
        try #require(list.blockRegions.lazy.compactMap { $0.itemViews[id] }.first, "\(id.rawValue) drew no row")
    }

    static func row(_ list: SidebarListView, _ id: WorkspaceID) throws -> WorkspaceRowView {
        try #require(list.rowViews[.workspace(id)] as? WorkspaceRowView, "\(id.rawValue) has no row")
    }

    static func x(_ list: SidebarListView, _ value: CGFloat, in view: NSView) -> CGFloat {
        list.convert(NSPoint(x: value, y: 0), from: view).x
    }

    /// Home's glyph sits in the one icon slot that starts where a text-only row's title starts (Leo 2026-10-28: "the
    /// alignment"). A pinned row draws no pin there (Leo 2026-11-23, ask c-b5d3e0efb6).
    @Test(arguments: cases, DensityPreset.allCases)
    func everyRowsLeadingGlyphSitsInTheIconSlot(_ c: Case, preset: DensityPreset) throws {
        try Self.at(c, preset: preset) {
            let (list, window) = Self.list(width: c.width)
            defer { window.close() }
            let home = try Self.item(list, Self.home.id), pin = try Self.item(list, Self.pinned.id)
            let loose = try Self.row(list, Self.loose)
            let textX = Self.x(list, loose.title.frame.minX, in: loose)
            // The slot every leading glyph's ink fills (`SidebarStyle.rowGlyphOpticalSide`, Lawrence 2026-11-09: one size).
            // A glyph wider than tall (Home's house) stands at the slot's height, starts on its leading edge (Lucas
            // 2026-11-24), and may run past its trailing edge up to `maxAspect` of it.
            let spill = SidebarStyle.rowGlyphOpticalSide * (SidebarOpticalGlyph.maxAspect - 1)
            let slot = textX...(textX + SidebarStyle.rowGlyphOpticalSide + spill)
            // The glyph's frame snaps its origin and its size to whole pixels (a crisp bitmap): up to half a 1x pixel each.
            let snapped = Self.tolerance + 0.5
            #expect(pin.pinInkFrame == nil, "\(c.testDescription): the pinned row draws a pin")
            let homeInk = try #require(home.glyphInkFrame, "Home drew no glyph")
            for (name, ink, row) in [("Home's glyph", homeInk, home)] {
                let minX = Self.x(list, ink.minX, in: row), maxX = Self.x(list, ink.maxX, in: row)
                #expect(minX >= slot.lowerBound - snapped && maxX <= slot.upperBound + snapped,
                        "\(c.testDescription): \(name) spans \(minX)...\(maxX), the icon slot \(slot)")
            }
        }
    }

    /// https://github.com/manaflow-ai/cmux/issues/38061: a pinned row's pin ("CLOUDMUX") did not line up under Home's
    /// house. Home's row and a pinned row share one fixed-width icon column (one x, one width), and Home's ink
    /// starts on its leading edge, where a text-only row's title starts (Lawrence 2026-11-09, "home/pin icons not left
<<<<<<< ours
    /// aligned with 'Fix…'"); the narrow pin centers in Home's glyph square (#42431), at every density, minimal mode, width and text size.
=======
    /// aligned with 'Fix…'"), at every density, minimal mode, width and text size.
>>>>>>> theirs
    @Test(arguments: cases, DensityPreset.allCases)
    func homesGlyphStartsOnTheTextOnlyTitlesEdge(_ c: Case, preset: DensityPreset) throws {
        try Self.at(c, preset: preset) {
            let (list, window) = Self.list(width: c.width)
            defer { window.close() }
            let home = try Self.item(list, Self.home.id)
            let homeColumn = list.convert(home.leadingColumnFrame, from: home)
            try #require(homeColumn.width > 0, "\(c.testDescription): Home has no icon column")
            let homeInk = list.convert(try #require(home.glyphInkFrame, "Home drew no glyph"), from: home)
            let loose = try Self.row(list, Self.loose)
            let titleX = Self.x(list, loose.title.frame.minX, in: loose)
            // Each glyph snaps to the window's pixel grid on its own, so on a 1x screen an edge or a center can land one
            // device pixel off a column that starts on a half point (as PinnedRowsShareHomeColumnTests allows).
            let pixel = max(Self.tolerance, 1 / max(1, window.backingScaleFactor))
            // Home's house stands at the rows' glyph height (Lucas 2026-11-16: as tall as the App Store's bag), so it is a
<<<<<<< ours
            // little wider than its square. Its ink starts on the column's edge, where a text-only title starts, and runs
            // past the square's trailing edge only (Lucas 2026-11-24: the red light, the house, a globe and a text-only
            // title on one line).
            #expect(abs(homeInk.minX - homeColumn.minX) <= pixel,
                    "\(c.testDescription): Home's glyph starts at \(homeInk.minX), its icon column at \(homeColumn.minX)")
            #expect(abs(homeInk.minX - titleX) <= pixel,
                    "\(c.testDescription): Home's glyph starts at \(homeInk.minX), a text-only title at \(titleX)")
            // The pin is a narrow mark: it centers in the glyph square Home's house starts (https://github.com/manaflow-ai/cmux/issues/42431).
            let centerLine = homeInk.minX + SidebarStyle.rowGlyphOpticalSide / 2
            #expect(abs(pinInk.midX - centerLine) <= pixel,
                    "\(c.testDescription): the pin centers at \(pinInk.midX), Home's glyph square at \(centerLine)")
=======
            // little wider than its square. Its ink starts on the column's edge, where a text-only title starts, and runs
            // past the square's trailing edge only (Lucas 2026-11-24: the red light, the house, a globe and a text-only
            // title on one line).
            #expect(abs(homeInk.minX - homeColumn.minX) <= pixel,
                    "\(c.testDescription): Home's glyph starts at \(homeInk.minX), its icon column at \(homeColumn.minX)")
            #expect(abs(homeInk.minX - titleX) <= pixel,
                    "\(c.testDescription): Home's glyph starts at \(homeInk.minX), a text-only title at \(titleX)")
>>>>>>> theirs
        }
    }

    /// Home's label and the title of a workspace row with an icon start at one text column; a text-only pinned row's
    /// title starts where a text-only workspace row's does, as it has no pin before it (Leo 2026-11-23, ask c-b5d3e0efb6).
    @Test(arguments: cases, DensityPreset.allCases)
    func titlesAfterALeadingGlyphStartAtOneColumn(_ c: Case, preset: DensityPreset) throws {
        try Self.at(c, preset: preset) {
            let (list, window) = Self.list(width: c.width)
            defer { window.close() }
            let home = try Self.item(list, Self.home.id), pin = try Self.item(list, Self.pinned.id)
            let iconRow = try Self.row(list, Self.icon)
            let homeTitle = Self.x(list, home.titleFrame.minX, in: home)
            let pinTitle = Self.x(list, pin.titleFrame.minX, in: pin)
            let iconTitle = Self.x(list, iconRow.title.frame.minX, in: iconRow)
            let loose = try Self.row(list, Self.loose)
            let looseTitle = Self.x(list, loose.title.frame.minX, in: loose)
            #expect(abs(looseTitle - pinTitle) <= Self.tolerance,
                    "\(c.testDescription): a text-only workspace row's title at \(looseTitle), the pinned title at \(pinTitle)")
            #expect(abs(homeTitle - iconTitle) <= Self.tolerance,
                    "\(c.testDescription): Home's label at \(homeTitle), an icon row's title at \(iconTitle)")
        }
    }
}
