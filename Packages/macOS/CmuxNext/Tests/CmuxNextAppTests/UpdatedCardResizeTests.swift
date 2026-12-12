import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// The native Updated card lays its words out at every sidebar width in the same layout pass that resizes it,
/// never a frame late or clipped during a divider drag (Leo 2026-12-08: "resize and move faster and be more
/// responsive when i move the dividers"), in the page's look: 12 in from every side, at least the composer's box.
@MainActor
@Suite(.serialized)
struct UpdatedCardResizeTests {
    static func text(line: String = "Fixed sidebar cards wrapping cleanly when dragging the sidebar divider narrower and wider") -> UpdatedCardText {
        let highlights = UpdateHighlights(
            version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
            notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 4), appcast: nil)
        var text = UpdatedCardText(highlights, background: false)
        text.line = line
        return text
    }

    static func card(width: CGFloat, text: UpdatedCardText = text()) -> UpdatedCardView {
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        view.text = text
        view.setFrameSize(NSSize(width: width, height: view.fittingHeight(width: width)))
        view.layout()
        return view
    }

    /// The narrowest sidebar's card, the default's and a wide one's.
    nonisolated static let widths: [CGFloat] = [150, 216, 300, 480]

    @Test(arguments: widths)
    func theWordsStandTheSideInsetInFromEveryEdge(width: CGFloat) {
        let view = Self.card(width: width)
        let l = view.layout(width: width)
        let side = UpdatedCardView.side, fonts = UpdatedCardView.fonts
        #expect(l.titleOrigin.x == side && l.noteOrigin.x == side)
        #expect(abs(l.titleBaseline - fonts.title.capHeight - side) < 0.01, "the title's capitals stand \(side) from the top")
        #expect(abs((l.noteBaselines.last ?? 0) - (l.height - side)) < 0.01, "the note's last baseline stands \(side) from the bottom")
        #expect(l.noteWidth == width - 2 * side)
        #expect(l.titleWidth == width - 2 * side - SidebarRowTokens.current.card.closeSide - SidebarRowTokens.current.card.gap)
        #expect(l.height >= LayoutGrid.composerBox * UpdatedCardView.scale)
        let firstNoteCap = (l.noteBaselines.first ?? 0) - fonts.note.capHeight
        #expect(firstNoteCap - l.titleBaseline >= SidebarRowTokens.current.card.titleSize * 0.5 - 0.01, "\(width): the note crowds the title")
        #expect(abs(view.titleLineMid - (side + fonts.title.capHeight / 2)) < 0.01)
    }

    @Test func aShortCardIsTheComposersBox() {
        let view = Self.card(width: 300, text: Self.text(line: "Faster"))
        #expect(view.fittingHeight(width: 300) == LayoutGrid.composerBox * UpdatedCardView.scale)
    }

    @Test func aNarrowerCardWrapsToMoreLinesAndAWiderOneToFewer() {
        let heights = Self.widths.map { Self.card(width: $0).fittingHeight(width: $0) }
        for (narrow, wide) in zip(heights, heights.dropFirst()) {
            #expect(narrow >= wide, "heights by width \(Self.widths): \(heights)")
        }
        #expect(heights.first! > heights.last!, "the long change wraps to more lines at 150 than at 480: \(heights)")
    }

    @Test func oneCardFollowsEveryWidthItIsGiven() {
        let view = Self.card(width: Self.widths[0])
        for width in Self.widths + Self.widths.reversed() {
            let height = view.fittingHeight(width: width)
            view.setFrameSize(NSSize(width: width, height: height))
            view.layout()
            #expect(view.layout(width: width) == Self.card(width: width).layout(width: width), "\(width)")
        }
    }

    @Test func theTitleStaysOnOneLine() {
        var text = Self.text()
        text.headline = "Updated to Nightly in the background, with a long tail that cannot fit"
        let narrow = Self.card(width: 150, text: text), wide = Self.card(width: 480, text: text)
        #expect(narrow.layout(width: 150).titleBaseline == wide.layout(width: 480).titleBaseline)
    }

    @Test func whileTheNotesLoadTheChangeLineIsOneLine() {
        let view = Self.card(width: 150)
        let loaded = view.fittingHeight(width: 150)
        view.loading = true
        #expect(view.layout(width: 150).noteBaselines.count == 1)
        #expect(view.fittingHeight(width: 150) <= loaded)
    }

    final class WrappingIsland: SidebarSurfaceIsland {
        let view = NSView()
        var contentHeight: CGFloat { contentHeight(width: view.bounds.width) }
        func contentHeight(width: CGFloat) -> CGFloat { width <= 0 ? 0 : (12_000 / width).rounded(.up) }
        var contentSettled: Bool { true }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        func close() {}
    }

    final class Surfaces: SidebarUpdateSurfaces {
        var islands: [WrappingIsland] = []
        func island(_ kind: SidebarUpdateSurfaceKind) -> any SidebarSurfaceIsland {
            let island = WrappingIsland()
            islands.append(island)
            return island
        }
    }

    @Test func theHostsHeightIsTheIslandsAtTheSlotsWidthInTheSamePass() throws {
        _ = NSApplication.shared
        let host = SidebarUpdatedCardHost(frame: NSRect(x: 0, y: 0, width: 216, height: 60))
        let surfaces = Surfaces()
        host.configure(SidebarUpdatedCard(title: "Updated", whatsNewTitle: "What's New", dismissLabel: "Close"))
        host.surfaces = surfaces
        defer { host.configure(nil) }
        let island = try #require(surfaces.islands.last)
        island.onHeightChange?()
        for width in Self.widths + Self.widths.reversed() {
            host.slotWidth = width
            host.holdFirstFrame()
            #expect(host.height == island.contentHeight(width: width), "\(width)")
        }
    }
}
