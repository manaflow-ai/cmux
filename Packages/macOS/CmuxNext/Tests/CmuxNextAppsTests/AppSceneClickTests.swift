import AppKit
@testable import CmuxNextApps
import CmuxNextTestSupport
import Testing

/// A click in an app scene reaches and taps the node drawn under the pointer, asked from the host down as AppKit does.
@MainActor @Suite(.serialized, .closesItsWindows) struct AppSceneClickTests {
    private static let rows = 6

    /// Six rows of 30 points with a button each, then a container of two lines, a clipped one whose child is wider
    /// than it, and nodes drawn off their frames: to the right, down, turned. The list is 360 points tall in a host of 400.
    private static func list() -> AppSceneModel {
        func box(_ id: String, _ type: AppSceneNodeType, _ width: Int, _ height: Int, _ more: [String: AppJSON] = [:]) -> AppSceneOp {
            let frame: [String: AppJSON] = ["frame": ["width": .number(Double(width)), "height": .number(Double(height))]]
            return .create(id: id, type: type.rawValue, props: frame.merging(more) { $1 })
        }
        var ops: [AppSceneOp] = [box("list", .vStack, 200, 360)]
        for i in 0 ..< rows {
            ops += [box("row\(i)", .zStack, 200, 30), box("button\(i)", .rectangle, 40, 20, ["onTap": true]), .children(id: "row\(i)", children: ["button\(i)"])]
        }
        ops += [box("nest", .vStack, 180, 60), box("first", .rectangle, 100, 30), box("second", .rectangle, 100, 30), .children(id: "nest", children: ["first", "second"]),
                box("clip", .zStack, 60, 20, ["clipped": true]), box("wide", .rectangle, 60, 20, ["offset": ["x": 30]]), .children(id: "clip", children: ["wide"]),
                box("moved", .rectangle, 20, 20, ["offset": ["x": 40]]), box("lowered", .rectangle, 20, 10, ["offset": ["y": 15]]),
                box("turned", .rectangle, 60, 4, ["rotation": 90, "scale": 0.5]),
                .children(id: "list", children: (0 ..< rows).map { "row\($0)" } + ["nest", "clip", "moved", "lowered", "turned"]), .root(id: "list")]
        let model = AppSceneModel()
        model.apply(ops)
        return model
    }

    @Test func aClickReachesTheNodeDrawnUnderIt() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let hosting = AppSceneHostingView(model: Self.list(), bundleDirectory: nil)
        hosting.frame = NSRect(x: 0, y: 0, width: 260, height: 400)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let parent = try #require(hosting.superview)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let nodes = views(hosting).compactMap { $0 as? AppSceneNodeNSView }
        /// The nearest node a click `dx`, `dy` from the middle of node `id`'s frame hits.
        func hit(_ id: String, dx: CGFloat = 0, dy: CGFloat = 0) throws -> String? {
            let node = try #require(nodes.first { $0.nodeID == id })
            let place = node.convert(NSPoint(x: node.bounds.midX + dx, y: node.bounds.midY + dy), to: parent)
            var view = hosting.hitTest(place)
            while let passed = view, !(passed is AppSceneNodeNSView) { view = passed.superview }
            return (view as? AppSceneNodeNSView)?.nodeID
        }

        for i in 0 ..< Self.rows {
            #expect(try hit("row\(i)", dx: 60) == "row\(i)")
            #expect(try hit("button\(i)") == "button\(i)")
        }
        #expect(try hit("first") == "first")
        #expect(try hit("second") == "second")
        #expect(try hit("moved", dx: 40) == "moved", "where it is drawn")
        #expect(try hit("moved") == "list", "its frame, where nothing is drawn")
        #expect(try hit("lowered", dx: 5, dy: 15) == "lowered", "drawn 15 points down")
        #expect(try hit("lowered", dx: 5, dy: -4) == "list", "its frame, where nothing is drawn")
        #expect(try hit("turned", dy: 12) == "turned", "60 by 4, turned upright at half size: 2 by 30")
        #expect(try hit("turned", dx: 12) == "list", "beside the upright drawing")
        #expect(try hit("wide", dx: 20) == "wide", "drawn 30 points right, inside the clip")
        #expect(try hit("wide", dx: -20) == "clip", "its frame, where only the container is")
        #expect(try hit("wide", dx: 45) == "list", "cut off by the clip")
        #expect(try hit("list", dy: 190) == nil, "below the list there is nothing")
    }

    private final class Recorder: AppSceneInteraction {
        var events: [String] = []
        func dispatch(node: String, event: String, payload: AppJSON) { events.append("\(node) \(event)") }
    }

    /// A button moved down in a card moved right, in a page drawn at half its size about its middle.
    @Test func aPressTapsAButtonInAScaledPage() throws {
        let model = AppSceneModel(), recorder = Recorder()
        model.interaction = recorder
        func size(_ width: Double, _ height: Double) -> AppJSON { ["width": .number(width), "height": .number(height)] }
        model.apply([.create(id: "page", type: "VStack", props: ["frame": size(200, 200), "scale": 0.5]),
                     .create(id: "card", type: "VStack", props: ["frame": size(100, 60), "offset": ["x": 20]]),
                     .create(id: "go", type: "Rectangle", props: ["frame": size(40, 20), "offset": ["y": 10], "onTap": true]),
                     .children(id: "card", children: ["go"]), .children(id: "page", children: ["card"]), .root(id: "page")])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let hosting = AppSceneHostingView(model: model, bundleDirectory: nil)
        hosting.frame = NSRect(x: 0, y: 0, width: 260, height: 400)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func node(_ id: String) throws -> AppSceneNodeNSView {
            try #require(views(hosting).lazy.compactMap { $0 as? AppSceneNodeNSView }.first { $0.nodeID == id })
        }
        let page = try node("page"), card = try node("card"), go = try node("go"), scene = try #require(page.superview)
        let inPage = NSPoint(x: card.frame.minX + go.frame.midX + 20, y: card.frame.minY + go.frame.midY + 10)
        let drawn = scene.convert(NSPoint(x: page.frame.midX + (inPage.x - page.bounds.midX) / 2,
                                          y: page.frame.midY + (inPage.y - page.bounds.midY) / 2), to: nil)
        let framed = go.convert(NSPoint(x: go.bounds.midX, y: go.bounds.midY), to: nil)
        func hit(_ place: NSPoint) throws -> NSView? { hosting.hitTest(try #require(hosting.superview).convert(place, from: nil)) }
        func event(_ type: NSEvent.EventType, _ place: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        #expect(try hit(drawn) === go, "where it is drawn")
        #expect(try hit(framed) !== go, "its frame, where nothing of it is drawn")
        go.mouseDown(with: try event(.leftMouseDown, drawn))
        go.mouseUp(with: try event(.leftMouseUp, framed))
        #expect(recorder.events.isEmpty, "let go away from it")
        go.mouseDown(with: try event(.leftMouseDown, drawn))
        go.mouseDragged(with: try event(.leftMouseDragged, drawn))
        go.mouseUp(with: try event(.leftMouseUp, drawn))
        #expect(recorder.events == ["go tap"])
    }
}
