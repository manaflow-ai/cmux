import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct SidebarSectionHeaderCacheTests {
    @Test func sectionHeaderCachesChevronTitleHeightAndInkAcrossRepeatConfigureHoverAndLayout() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-section-hdr-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let header = SidebarSectionHeaderView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        header.appearance = NSAppearance(named: .aqua)

        var chevronLookups = 0
        header.resolveChevron = { collapsed in
            chevronLookups += 1
            return SidebarStyle.chevron(collapsed: collapsed)
        }
        var heightMeasures = 0
        header.measureTitleHeight = { label in
            heightMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        var inkApplies = 0
        header.onApplyInk = { inkApplies += 1 }

        DensityTokens.$scoped.withValue(compact) {
            header.configure(title: "Pinned", collapsed: false)
            #expect(chevronLookups == 1)

            // Repeat configure with identical title/collapsed is a no-op.
            header.needsLayout = false
            header.configure(title: "Pinned", collapsed: false)
            #expect(!header.needsLayout)
            #expect(chevronLookups == 1)

            // Hover toggle does not re-lookup chevron image.
            header.isHovered = true
            header.isHovered = false
            #expect(chevronLookups == 1)

            // Collapsing looks up collapsed chevron once.
            header.configure(title: "Pinned", collapsed: true)
            #expect(chevronLookups == 2)

            // Repeated layout() caches title height for unchanged title + font.
            header.layout()
            header.layout()
            #expect(heightMeasures == 1)

            // Title change invalidates height cache.
            header.configure(title: "Workspaces", collapsed: true)
            header.layout()
            #expect(heightMeasures == 2)

            // updateLayer caches text/chevron ink across same-appearance redraws and updates on appearance flip.
            header.updateLayer()
            #expect(inkApplies == 1)
            header.updateLayer()
            #expect(inkApplies == 1)

            header.appearance = NSAppearance(named: .darkAqua)
            header.needsDisplay = false
            header.viewDidChangeEffectiveAppearance()
            #expect(header.needsDisplay)
            header.updateLayer()
            #expect(inkApplies == 2)
        }

        // Density/font change invalidates cached title height and chevron glyph size.
        let beforeRoomy = heightMeasures
        let beforeRoomyChevron = chevronLookups
        DensityTokens.$scoped.withValue(roomy) {
            header.layout()
            header.layout()
        }
        #expect(heightMeasures == beforeRoomy + 1)
        #expect(chevronLookups == beforeRoomyChevron + 1)
    }
}
