import AppKit
@testable import CmuxNextApps
import QuartzCore
import Testing

@MainActor
struct AppSceneProgressShapeZeroShiftTests {
    @Test func progressBarsDisableImplicitHiddenAction() throws {
        let initial = AppSceneNode(type: .progressView, props: ["value": .number(0.4)])
        let view = AppSceneProgressNSView(id: "prog", node: initial)
        view.frame = NSRect(x: 0, y: 0, width: 160, height: 20)
        view.layoutSubtreeIfNeeded()

        let bars = (view.layer?.sublayers ?? []).filter { $0.cornerRadius == 2 }
        #expect(bars.count == 2)
        for bar in bars {
            for key in ["bounds", "position", "backgroundColor", "hidden"] {
                #expect(bar.action(forKey: key) is NSNull, "progress bar layer should disable implicit action for \(key)")
            }
        }

        view.configure(AppSceneNode(type: .progressView, props: [:]))
        for bar in bars {
            #expect(bar.isHidden)
            #expect(bar.animationKeys() ?? [] == [])
        }
    }

    @Test func shapeGradientAndMaskDisableImplicitActions() throws {
        let gradientNode = AppSceneNode(type: .circle, props: [
            "size": .number(32),
            "stroke": .string("accent"),
            "strokeWidth": .number(2),
            "gradient": .object(["colors": .array([.string("accent"), .string("secondary")])]),
        ])
        let view = AppSceneShapeNSView(id: "ring", node: gradientNode)
        view.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        view.layoutSubtreeIfNeeded()
        view.paint()

        let host = try #require(view.layer?.sublayers?.first)
        let gradient = try #require(host.sublayers?.compactMap { $0 as? CAGradientLayer }.first)
        let mask = try #require(gradient.mask as? CAShapeLayer)

        for key in ["bounds", "position", "colors", "startPoint", "endPoint", "hidden"] {
            #expect(gradient.action(forKey: key) is NSNull, "gradient layer should disable implicit action for \(key)")
        }
        for key in ["path", "bounds", "position", "strokeStart", "strokeEnd", "fillColor", "strokeColor", "lineWidth"] {
            #expect(mask.action(forKey: key) is NSNull, "gradientMask should disable implicit action for \(key)")
        }
    }
}
