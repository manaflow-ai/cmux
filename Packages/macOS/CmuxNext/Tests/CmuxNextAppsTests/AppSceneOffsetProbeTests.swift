import AppKit
@testable import CmuxNextApps
import CmuxNextTestSupport
import Testing

/// Probe, never merged: does a node's offset stay on its layer once the window commits, on screen and off it?
@MainActor @Suite(.serialized, .closesItsWindows) struct AppSceneOffsetProbeTests {
    @Test(arguments: [false, true], ["ZStack", "VStack"]) func offset(onScreen: Bool, stack type: String) throws {
        let model = AppSceneModel()
        model.apply([.create(id: "stack", type: type, props: ["frame": ["width": 100, "height": 40]]),
                     .create(id: "button", type: "Rectangle", props: ["frame": ["width": 20, "height": 20], "offset": ["x": 40], "onTap": true]),
                     .children(id: "stack", children: ["button"]), .root(id: "stack")])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 260, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        if onScreen { window.orderFrontRegardless() }
        let hosting = AppSceneHostingView(model: model, bundleDirectory: nil)
        hosting.frame = NSRect(x: 0, y: 0, width: 260, height: 400)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let button = try #require(views(hosting).lazy.compactMap { $0 as? AppSceneNodeNSView }.first { $0.nodeID == "button" })
        func say(_ when: String) {
            let layer = button.layer
            let shown = layer?.presentation()
            print("PROBE offset onScreen=\(onScreen) \(type) \(when): m41=\(layer?.transform.m41 ?? -1) shown=\(shown?.transform.m41 ?? -1) layerFrame=\(layer?.frame ?? .zero) position=\(layer?.position ?? .zero) anchor=\(layer?.anchorPoint ?? .zero) view=\(button.frame)")
        }
        say("laid out")
        CATransaction.flush()
        say("flushed")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        say("0.3 s later")
        button.needsDisplay = true
        window.displayIfNeeded()
        CATransaction.flush()
        say("drawn again")
        hosting.setFrameSize(NSSize(width: 250, height: 390))
        window.layoutIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        say("resized")
    }
}
