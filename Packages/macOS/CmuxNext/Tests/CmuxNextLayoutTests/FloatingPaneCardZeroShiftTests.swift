import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor struct FloatingPaneCardZeroShiftTests {
    @Test func floatingPaneCardLayersDisableImplicitActions() throws {
        let card = FloatingPaneCardView(pane: "float-zero-shift")
        #expect(card.subviews.count == 2)

        let shadeLayer = try #require(card.subviews[0].layer?.sublayers?.first)
        let shadeMask = try #require(shadeLayer.mask as? CAShapeLayer)
        let surfaceLayers = try #require(card.subviews[1].layer?.sublayers)
        #expect(surfaceLayers.count == 4)

        let expectedKeys = [
            "bounds", "position", "frame", "path", "fillColor", "strokeColor", "lineWidth",
            "backgroundColor", "cornerRadius", "shadowPath", "shadowOpacity", "shadowRadius",
            "shadowOffset", "mask",
        ]
        for layer in [shadeLayer, shadeMask] + surfaceLayers {
            for key in expectedKeys {
                #expect(layer.actions?[key] is NSNull, "FloatingPaneCardView layer must suppress implicit \(key) action")
            }
        }
    }
}
