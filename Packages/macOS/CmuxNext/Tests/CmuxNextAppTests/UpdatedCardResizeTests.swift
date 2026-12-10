import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// The native Updated card wraps its words at every sidebar width in the same layout pass that
/// resizes it, never a frame late or clipped during a divider drag.
@MainActor
@Suite(.serialized)
struct UpdatedCardResizeTests {
    static func text() -> UpdatedCardText {
        let highlights = UpdateHighlights(
            version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
            notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 4), appcast: nil)
        var text = UpdatedCardText(highlights, background: false)
        text.line = "Fixed sidebar cards wrapping cleanly when dragging the sidebar divider narrower and wider"
        return text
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
            #expect(label.size(forWidth: label.frame.width).height <= label.frame.height + 0.5,
                    "\(width): \(label.stringValue) needs \(label.size(forWidth: label.frame.width).height), has \(label.frame.height)")
        }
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
