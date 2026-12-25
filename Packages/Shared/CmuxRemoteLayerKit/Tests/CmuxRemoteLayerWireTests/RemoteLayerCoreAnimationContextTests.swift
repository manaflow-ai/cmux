import Foundation
import QuartzCore
import Testing
@testable import CmuxRemoteLayerWire

/// The private QuartzCore methods ``RemoteLayerCoreAnimationContext`` calls. A misspelled selector would not trap (each
/// call asks `responds(to:)` first) but would quietly leave panes without a context or without fences, so each one is
/// checked against QuartzCore's spelling and against the classes this macOS ships.
@Suite("Core Animation context methods")
struct RemoteLayerCoreAnimationContextTests {
    @Test("-[CALayer context] is spelled as QuartzCore's and this macOS has it")
    func layerContext() {
        let selector = #selector(RemoteLayerCoreAnimationMethods.context)
        #expect(NSStringFromSelector(selector) == "context")
        #expect(CALayer.instancesRespond(to: selector))
    }

    @Test("each CAContext method is spelled as QuartzCore's and this macOS has it")
    func contextMethods() throws {
        let contextClass = try #require(NSClassFromString("CAContext") as? NSObject.Type)
        let methods: [(Selector, String)] = [
            (#selector(RemoteLayerCoreAnimationMethods.contextId), "contextId"),
            (#selector(RemoteLayerCoreAnimationMethods.createFencePort), "createFencePort"),
            (#selector(RemoteLayerCoreAnimationMethods.setFencePort(_:)), "setFencePort:"),
            (#selector(RemoteLayerCoreAnimationMethods.invalidateFences), "invalidateFences"),
        ]
        for (selector, name) in methods {
            #expect(NSStringFromSelector(selector) == name)
            #expect(contextClass.instancesRespond(to: selector), "CAContext has no \(name)")
        }
    }

    @Test("a layer in no window's tree has no context")
    @MainActor
    func noContextOutsideAWindow() {
        let layer = CALayer()
        layer.addSublayer(CALayer())
        #expect(RemoteLayerCoreAnimationContext(layer: layer) == nil)
        #expect(RemoteLayerCoreAnimationContext(layer: layer.sublayers?.first ?? layer) == nil)
    }
}
