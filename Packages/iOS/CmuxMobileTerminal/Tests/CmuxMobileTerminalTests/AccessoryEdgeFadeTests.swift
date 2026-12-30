import CoreGraphics
import Testing
import UIKit

@testable import CmuxMobileTerminal

@Suite("Accessory leading-edge scroll fade")
struct AccessoryEdgeFadeTests {
    @Test("edge stays fully opaque at rest and during leading bounce")
    func opaqueAtRest() {
        #expect(AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: 0) == 1)
        // Rest position when the host carries the 4pt inter-button gap as a
        // leading content inset: still no fade until a key reaches the edge.
        #expect(AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: -4) == 1)
        #expect(AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: -30) == 1)
    }

    @Test("fade ramps linearly with the first points of scroll")
    func incrementalRamp() {
        let quarter = AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: 6, fadeWidth: 24)
        let half = AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: 12, fadeWidth: 24)
        #expect(abs(quarter - 0.75) < 0.0001)
        #expect(abs(half - 0.5) < 0.0001)
    }

    @Test("fade saturates once scrolled a full band width")
    func saturates() {
        #expect(AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: 24, fadeWidth: 24) == 0)
        #expect(AccessoryEdgeFadeScrollView.leadingEdgeAlpha(contentOffsetX: 500, fadeWidth: 24) == 0)
    }

    @Test("band fraction spans the band, clamped to degenerate viewports")
    func bandFraction() {
        #expect(abs(AccessoryEdgeFadeScrollView.fadeBandFraction(viewportWidth: 240, fadeWidth: 24) - 0.1) < 0.0001)
        #expect(AccessoryEdgeFadeScrollView.fadeBandFraction(viewportWidth: 10, fadeWidth: 24) == 1)
        #expect(AccessoryEdgeFadeScrollView.fadeBandFraction(viewportWidth: 0, fadeWidth: 24) == 0)
    }

    @Test("trailing fade releases over the last band of scroll")
    func trailingRamp() {
        #expect(AccessoryEdgeFadeScrollView.trailingEdgeAlpha(remainingOffsetX: 360, fadeWidth: 24) == 0)
        #expect(abs(AccessoryEdgeFadeScrollView.trailingEdgeAlpha(remainingOffsetX: 6, fadeWidth: 24) - 0.75) < 0.0001)
        #expect(AccessoryEdgeFadeScrollView.trailingEdgeAlpha(remainingOffsetX: 0, fadeWidth: 24) == 1)
        // Trailing bounce and content that fits stay fully opaque.
        #expect(AccessoryEdgeFadeScrollView.trailingEdgeAlpha(remainingOffsetX: -30, fadeWidth: 24) == 1)
    }

    @Test("held glass gets vertical mask overscan")
    func heldGlassMaskOverscan() {
        let rowBounds = CGRect(x: 0, y: 0, width: 240, height: 28)
        let maskBounds = AccessoryEdgeFadeScrollView.maskBounds(for: rowBounds)

        #expect(maskBounds.minX == rowBounds.minX)
        #expect(maskBounds.maxX == rowBounds.maxX)
        #expect(maskBounds.minY < rowBounds.minY)
        #expect(maskBounds.maxY > rowBounds.maxY)
        #expect(maskBounds.midY == rowBounds.midY)
    }

    @MainActor
    @Test("keys running past the trailing edge fade out instead of being cut")
    func trailingEdgeFadesWhileKeysOverflow() throws {
        let row = AccessoryEdgeFadeScrollView(frame: CGRect(x: 0, y: 0, width: 240, height: 28))
        row.contentSize = CGSize(width: 600, height: 28)

        row.contentOffset = .zero
        row.layoutIfNeeded()
        #expect(try Self.maskEdgeAlphas(of: row).trailing == 0)

        // A few points short of the end, the fade has partly released.
        row.contentOffset = CGPoint(x: 600 - 240 - 12, y: 0)
        row.layoutIfNeeded()
        let nearEnd = try Self.maskEdgeAlphas(of: row).trailing
        #expect(abs(nearEnd - 0.5) < 0.0001)

        // At the end the last key renders fully, and so does a row that fits.
        row.contentOffset = CGPoint(x: 600 - 240, y: 0)
        row.layoutIfNeeded()
        #expect(try Self.maskEdgeAlphas(of: row).trailing == 1)

        row.contentOffset = .zero
        row.contentSize = CGSize(width: 200, height: 28)
        row.layoutIfNeeded()
        #expect(try Self.maskEdgeAlphas(of: row).trailing == 1)
    }

    @MainActor
    @Test("a narrow row keeps both fades in order")
    func narrowRowKeepsGradientStopsOrdered() throws {
        let row = AccessoryEdgeFadeScrollView(frame: CGRect(x: 0, y: 0, width: 30, height: 28))
        row.contentSize = CGSize(width: 600, height: 28)
        row.contentOffset = CGPoint(x: 100, y: 0)
        row.layoutIfNeeded()

        let mask = try #require(row.layer.mask as? CAGradientLayer)
        let locations = try #require(mask.locations).map(\.doubleValue)
        #expect(locations == locations.sorted())
    }

    @MainActor
    private static func maskEdgeAlphas(of row: AccessoryEdgeFadeScrollView) throws -> (leading: CGFloat, trailing: CGFloat) {
        let mask = try #require(row.layer.mask as? CAGradientLayer)
        let colors = try #require(mask.colors as? [CGColor])
        let first = try #require(colors.first?.alpha)
        let last = try #require(colors.last?.alpha)
        return (first, last)
    }

    @MainActor
    @Test("shortcut row keeps native horizontal scroll physics")
    func shortcutRowKeepsNativeScrollPhysics() throws {
        let input = TerminalInputTextView()
        let scrollView = try #require(Self.findAccessoryScrollView(in: input.toolbarView))

        #expect(scrollView.bounces)
        #expect(scrollView.alwaysBounceHorizontal)
        #expect(scrollView.decelerationRate == .normal)
    }

    @MainActor
    @Test("shortcut row defers layout correction during an active gesture")
    func defersOffsetCorrectionDuringGesture() {
        let input = TerminalInputTextView()
        let decision = input.accessoryOffsetDecision(
            geometryChanged: true,
            interactionActive: true,
            previousOffset: 100,
            currentOffset: 130,
            minimumOffset: 0,
            maximumOffset: 120,
            wasAtLeadingEdge: false,
            wasAtTrailingEdge: true
        )

        #expect(decision == .deferUntilScrollEnds)
    }

    @MainActor
    @Test("shortcut row clamps stale overscroll after the gesture ends")
    func clampsStaleOverscrollAfterGesture() {
        let input = TerminalInputTextView()
        let decision = input.accessoryOffsetDecision(
            geometryChanged: true,
            interactionActive: false,
            previousOffset: 100,
            currentOffset: 130,
            minimumOffset: 0,
            maximumOffset: 120,
            wasAtLeadingEdge: false,
            wasAtTrailingEdge: true,
            preserveEdge: false
        )

        #expect(decision == .set(120))
    }

    @MainActor
    @Test("shortcut row keeps the trailing edge through a resting resize")
    func keepsTrailingEdgeThroughResize() {
        let input = TerminalInputTextView()
        let decision = input.accessoryOffsetDecision(
            geometryChanged: true,
            interactionActive: false,
            previousOffset: 100,
            currentOffset: 100,
            minimumOffset: 0,
            maximumOffset: 120,
            wasAtLeadingEdge: false,
            wasAtTrailingEdge: true
        )

        #expect(decision == .set(120))
    }

    @MainActor
    private static func findAccessoryScrollView(in view: UIView) -> AccessoryEdgeFadeScrollView? {
        if let scrollView = view as? AccessoryEdgeFadeScrollView {
            return scrollView
        }
        for subview in view.subviews {
            if let scrollView = findAccessoryScrollView(in: subview) {
                return scrollView
            }
        }
        return nil
    }
}
