import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// Leo 2026-12-01: "the updated to nightly card ... i just wanna make sure it's responsive to when i resize the
/// sidebar". The native card wrapped nothing (one truncated line each, a fixed height), so a narrow sidebar cut
/// the top change to "…" and a wide one kept its two lines. Now its words wrap at the card's width, its height
/// is theirs at the width the sidebar's layout pass gives it, and the x keeps the title's first line.
@MainActor
@Suite(.serialized)
struct UpdatedCardResizeTests {
    nonisolated static let longChange = "A Finder drop of many files onto a terminal keeps every one of their paths, quoted, in the order they were picked"

    static func text() -> UpdatedCardText {
        let notes = ReleaseNotes(version: 1, build: "200", shortVersion: "1.0.0-nightly.200", date: "", highlights: [],
                                 changes: [], summary: [.init(group: "fixed", title: longChange)])
        return UpdatedCardText(UpdatedCardNativeTests.highlights(), background: false, span: [notes])
    }

    static func card(width: CGFloat) -> UpdatedCardView {
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        view.text = text()
        view.setFrameSize(NSSize(width: width, height: view.fittingHeight(width: width)))
        view.layout()
        return view
    }

    /// The narrowest sidebar's card, the default's and a wide one's.
    nonisolated static let widths: [CGFloat] = [150, 216, 300, 480]

    @Test(arguments: widths)
    func everyWordShowsInsideTheCardAtItsWidth(width: CGFloat) {
        let view = Self.card(width: width)
        let frames = view.frames(width: width)
        let labels = view.subviews.compactMap { $0 as? ChromeLabel }
        for label in labels where !label.isHidden {
            #expect(label.frame.minX >= 0 && label.frame.maxX <= width + 0.5, "\(width): \(label.stringValue) overflows \(label.frame)")
            #expect(label.frame.maxY <= view.bounds.height + 0.5, "\(width): \(label.stringValue) is clipped at the bottom")
            // Nothing truncated: the label is as tall as its words wrapped at its width.
            #expect(label.size(forWidth: label.frame.width).height <= label.frame.height + 0.5,
                    "\(width): \(label.stringValue) needs \(label.size(forWidth: label.frame.width).height), has \(label.frame.height)")
        }
        // The headline stops short of the host's x, which sits on its first line.
        #expect(frames.headline.maxX <= width - SidebarRowTokens.current.card.paddingX - SidebarRowTokens.current.card.closeSide + 0.5)
        #expect(view.titleLineMid > frames.headline.minY && view.titleLineMid < frames.headline.minY + 30)
        #expect(frames.line.minY >= frames.headline.maxY, "\(width): the change line overlaps the headline")
    }

    @Test func aNarrowerCardWrapsToMoreLinesAndAWiderOneToFewer() {
        let heights = Self.widths.map { Self.card(width: $0).fittingHeight(width: $0) }
        for (narrow, wide) in zip(heights, heights.dropFirst()) {
            #expect(narrow >= wide, "heights by width \(Self.widths): \(heights)")
        }
        #expect(heights.first! > heights.last!, "the long change wraps to more lines at 150 than at 480: \(heights)")
    }

    /// One card resized across every width, as a dragged divider does: each width's layout is that width's own,
    /// never one measured before (no stale measure, no frame late).
    @Test func oneCardFollowsEveryWidthItIsGiven() {
        let view = Self.card(width: Self.widths[0])
        for width in Self.widths + Self.widths.reversed() {
            let height = view.fittingHeight(width: width)
            view.setFrameSize(NSSize(width: width, height: height))
            view.layout()
            #expect(view.frames(width: width) == Self.card(width: width).frames(width: width), "\(width)")
            let line = view.subviews.compactMap { $0 as? ChromeLabel }.max { $0.frame.maxY < $1.frame.maxY }
            #expect(abs((line?.frame.maxY ?? 0) + SidebarRowTokens.current.card.paddingY - height) <= 1, "\(width): the words end off the card's padding")
        }
    }

    /// A width-aware island (the native card's contract).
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

    /// The slot gives the host its width, then reads its height, in one layout pass: the height is the
    /// island's at that width at once, with no report from the island in between.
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
