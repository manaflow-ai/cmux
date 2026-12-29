import AppKit
import QuartzCore
import Testing
@testable import CmuxNextDesign

@MainActor
struct HoverCardAccessoryZeroShiftTests {
    @Test func accessorySublayersDisableImplicitActionsAcrossLayoutAndColorUpdates() throws {
        let view = HoverCardAccessoryView(frame: NSRect(x: 0, y: 0, width: 48, height: 16))
        let shapes = try #require(view.layer?.sublayers?.compactMap { $0 as? CAShapeLayer })
        #expect(shapes.count >= 2)

        for shape in shapes {
            let actions = try #require(shape.actions)
            for key in ["bounds", "position", "path", "fillColor", "strokeColor", "lineWidth"] {
                #expect(actions[key] is NSNull, "Expected \(key) implicit CA action to be disabled on HoverCardAccessoryView sublayer")
            }
        }

        view.accessory = .ring(0.6, tone: .merged)
        view.layoutSubtreeIfNeeded()
        view.applyColors()

        for shape in shapes {
            #expect((shape.animationKeys() ?? []).isEmpty)
        }
    }
}
