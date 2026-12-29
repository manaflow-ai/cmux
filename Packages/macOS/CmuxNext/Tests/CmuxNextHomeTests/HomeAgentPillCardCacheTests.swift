import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor
@Suite(.serialized)
struct HomeAgentPillCardCacheTests {
    @Test func fittingHeightCachesMeasurementsAndInvalidatesOnScaleOrButtonChange() {
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }

        let card = HomeAgentPillCard(peer: "a1", title: "Audit performance", status: "Starts next", start: {})
        var measures = 0
        card.measureHeight = { stack in
            measures += 1
            stack.layoutSubtreeIfNeeded()
            return ceil(stack.fittingSize.height)
        }

        let first = card.fittingHeight(scale: 2)
        #expect(measures == 1)
        #expect(first > 0)

        // Repeat query with unchanged userScale, button title, and backing scale hits cache.
        let second = card.fittingHeight(scale: 2)
        #expect(second == first)
        #expect(measures == 1)

        // Changing backing scale invalidates the measurement cache.
        _ = card.fittingHeight(scale: 1)
        #expect(measures == 2)

        // Changing Typography.userScale invalidates the measurement cache.
        design.setOverride(.chromeFontSize, (previous ?? Metrics.tokens.bodySize) + 2)
        _ = card.fittingHeight(scale: 1)
        #expect(measures == 3)

        // Changing start button title (startFailed / startNow) invalidates the measurement cache.
        card.startNowButton?.title = "Starting..."
        _ = card.fittingHeight(scale: 1)
        #expect(measures == 4)
        _ = card.fittingHeight(scale: 1)
        #expect(measures == 4)
    }
}
