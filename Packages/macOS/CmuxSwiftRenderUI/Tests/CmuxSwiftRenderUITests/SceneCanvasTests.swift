import AppKit
@testable import CmuxSwiftRenderUI
import SwiftUI
import Testing

@MainActor
struct SceneCanvasTests {
    private let source = """
    const [label, setLabel] = signal("first");
    const [picked, setPicked] = signal("none");
    sidebar(() => VStack([
        Canvas({
            content: () => ({
                items: [
                    { x: 0, y: 0, w: 100, h: 16, r: 3, fill: "#336699" },
                    { x: 4, y: 0, w: 92, h: 16, text: label(), size: 10, color: "white" },
                ],
                targets: [
                    { key: "under", x: 0, y: 0, w: 200, h: 40 },
                    { key: "bar", x: 0, y: 0, w: 100, h: 16, cursor: "pointer",
                      tip: [{ text: "what it is for", size: 11, weight: "semibold" }],
                      menu: [{ action: "copy", title: "Copy job id" }] },
                ],
            }),
            onTap: (e) => setPicked(e.key + ":" + (e.action || "click")),
        }).frame({ width: 200, height: 40 }),
        Text(() => picked()),
    ]))
    globalThis.relabel = () => setLabel("second");
    """

    @Test func contentReachesTheNodeAndFollowsItsBinding() throws {
        let runtime = SidebarJSRuntime()
        #expect(runtime.start(source: source))
        #expect(runtime.errorMessage == nil)
        let root = try #require(runtime.store.rootId.flatMap { runtime.store.node($0) })
        let canvas = try #require(runtime.store.node(root.children[0]))
        #expect(canvas.type == "canvas")
        let content = SceneCanvasCache().content(for: canvas.string("content"))
        #expect(content.items.count == 2)
        #expect(content.items[1].text == "first")
        #expect(content.targets.map(\.key) == ["under", "bar"])
        #expect(content.targets[1].menu == [.init(action: "copy", title: "Copy job id")])
        // No node-level tap: the canvas resolves its own targets.
        #expect(canvas.props["tappable"] == nil)
    }

    @Test func tapsCarryTheTargetKeyAndMenuAction() throws {
        let runtime = SidebarJSRuntime()
        #expect(runtime.start(source: source))
        let root = try #require(runtime.store.rootId.flatMap { runtime.store.node($0) })
        let canvasId = root.children[0]
        let text = { runtime.store.node(root.children[1])?.string("text") }
        #expect(text() == "none")
        runtime.dispatchEvent(nodeId: canvasId, event: "tap", payload: ["key": "bar"])
        #expect(text() == "bar:click")
        runtime.dispatchEvent(nodeId: canvasId, event: "tap", payload: ["key": "bar", "action": "copy"])
        #expect(text() == "bar:copy")
    }

    @Test func theLastTargetUnderThePointerWins() {
        let content = SceneCanvasContent(targets: [
            .init(key: "under", x: 0, y: 0, w: 200, h: 40),
            .init(key: "bar", x: 0, y: 0, w: 100, h: 16),
        ])
        #expect(content.target(at: CGPoint(x: 50, y: 8)).map { content.targets[$0].key } == "bar")
        #expect(content.target(at: CGPoint(x: 150, y: 8)).map { content.targets[$0].key } == "under")
        #expect(content.target(at: CGPoint(x: 250, y: 8)) == nil)
    }

    @Test func malformedContentDrawsNothing() {
        let cache = SceneCanvasCache()
        #expect(cache.content(for: "{\"items\": 3}") == .empty)
        #expect(cache.content(for: nil) == .empty)
    }

    @Test func omittedListsAreEmptyNotAFailedDecode() {
        let drawing = SceneCanvasCache().content(for: #"{"items":[{"x":0,"y":0,"w":100,"h":16,"fill":"red"}]}"#)
        #expect(drawing.items.count == 1)
        #expect(drawing.targets.isEmpty)
        let targetsOnly = SceneCanvasCache().content(for: #"{"targets":[{"key":"k","x":0,"y":0,"w":1,"h":1}],"items":null}"#)
        #expect(targetsOnly.targets.map(\.key) == ["k"])
        #expect(targetsOnly.items.isEmpty)
        #expect(SceneCanvasCache().content(for: #"{"items":[{"x":0}],"targets":[]}"#) == .empty)
    }

    @Test func voiceOverReadsTheLabelThenTheCardThenTheKey() {
        let content = SceneCanvasCache().content(for: """
        {"targets":[
          {"key":"a","x":0,"y":0,"w":1,"h":1,"label":"Build 42","tip":[{"text":"ignored"}]},
          {"key":"b","x":0,"y":0,"w":1,"h":1,"tip":[{"text":"Build 43"}]},
          {"key":"c","x":0,"y":0,"w":1,"h":1}
        ]}
        """)
        #expect(content.targets.map(\.spokenLabel) == ["Build 42", "Build 43", "c"])
    }

    @Test func contentIsBounded() throws {
        let item = #"{"x":0,"y":0,"w":1,"h":1}"#
        let target = #"{"key":"k","x":0,"y":0,"w":1,"h":1}"#
        let items = Array(repeating: item, count: SceneCanvasCache.maxItems + 5).joined(separator: ",")
        let targets = Array(repeating: target, count: SceneCanvasCache.maxTargets + 5).joined(separator: ",")
        let content = SceneCanvasCache().content(for: "{\"items\":[\(items)],\"targets\":[\(targets)]}")
        #expect(content.items.count == SceneCanvasCache.maxItems)
        #expect(content.targets.count == SceneCanvasCache.maxTargets)
    }

    @Test func rendersAtItsFrameSize() throws {
        let runtime = SidebarJSRuntime()
        #expect(runtime.start(source: source))
        let rootId = try #require(runtime.store.rootId)
        let host = NSHostingController(rootView: SceneNodeView(nodeId: rootId).environment(\.sceneStore, runtime.store))
        let size = host.sizeThatFits(in: CGSize(width: 300, height: 400))
        #expect(size.width >= 200)
        #expect(size.height >= 40)
    }
}
