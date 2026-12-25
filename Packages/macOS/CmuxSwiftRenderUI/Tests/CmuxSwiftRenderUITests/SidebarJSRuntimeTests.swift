import AppKit
import CmuxSwiftRender
@testable import CmuxSwiftRenderUI
import Testing

@MainActor
struct SidebarJSRuntimeTests {
    /// Actions dispatch one main-queue turn after the event (paint-before-
    /// command); suspend so the queued dispatch runs before asserting.
    private func pumpActions() async {
        for _ in 0..<5 { await Task.yield() }
    }

    @Test func buildsRetainedScene() {
        let runtime = SidebarJSRuntime()
        let ok = runtime.start(source: """
        sidebar(() => VStack({ spacing: 8 }, [
            Text("Hello").font("headline"),
            Divider(),
        ]))
        """)
        #expect(ok)
        #expect(runtime.errorMessage == nil)
        let root = runtime.store.rootId.flatMap { runtime.store.node($0) }
        #expect(root?.type == "vstack")
        #expect(root?.double("spacing") == 8)
        let first = root?.children.first.flatMap { runtime.store.node($0) }
        #expect(first?.string("text") == "Hello")
        #expect(first?.string("font") == "headline")
    }

    /// https://github.com/manaflow-ai/cmux/issues/26306: `Image()` only
    /// took an SF Symbol name, so a sidebar could not draw the agent marks
    /// cmux bundles. Both the name form and `{ asset }` reach the node.
    @Test func imageCarriesBundledAssetNames() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => HStack([
            Image("AgentIcons/Codex"),
            Image({ asset: "AgentIcons/Claude" }).size(16),
            Image("star.fill"),
        ]))
        """)
        #expect(runtime.errorMessage == nil)
        let root = try! #require(runtime.store.rootId.flatMap { runtime.store.node($0) })
        let byName = try! #require(runtime.store.node(root.children[0]))
        let byAsset = try! #require(runtime.store.node(root.children[1]))
        let symbol = try! #require(runtime.store.node(root.children[2]))
        #expect(byName.string("systemName") == "AgentIcons/Codex")
        #expect(byAsset.string("asset") == "AgentIcons/Claude")
        #expect(byAsset.double("size") == 16)
        #expect(symbol.string("systemName") == "star.fill")
    }

    @Test func reactiveImageNamesUpdateInPlace() throws {
        let runtime = SidebarJSRuntime()
        #expect(runtime.start(source: """
        sidebar(() => HStack([
            Image(() => data.icon()),
            Image({ asset: () => data.icon() }),
        ]))
        """))
        let root = try #require(runtime.store.rootId.flatMap { runtime.store.node($0) })
        let nameId = root.children[0]
        let assetId = root.children[1]
        for name in ["AgentIcons/Codex", "AgentIcons/Claude", "person.fill"] {
            runtime.updateData(key: "icon", value: .string(name))
            #expect(runtime.store.node(nameId)?.string("systemName") == name)
            #expect(runtime.store.node(assetId)?.string("asset") == name)
            #expect(runtime.store.node(try #require(runtime.store.rootId))?.children == [nameId, assetId])
        }
        #expect(runtime.errorMessage == nil)
    }

    @Test func bundledImageResolvesOnlyAgentIcons() throws {
        let fixture = try SidebarImageTestBundle()
        defer { try? FileManager.default.removeItem(at: fixture.url) }
        let resolver = DSLBundledImageResolver(bundle: fixture.bundle)
        #expect(resolver.bundledImage("AgentIcons/Codex") != nil)
        // Even an existing image outside the allowed namespace stays a symbol.
        #expect(fixture.bundle.image(forResource: "AppIcon") != nil)
        #expect(resolver.bundledImage("AppIcon") == nil)
        #expect(resolver.bundledImage("AgentIcons/") == nil)
        #expect(resolver.bundledImage("star.fill") == nil)
        #expect(resolver.bundledImage(nil) == nil)
        #expect(resolver.bundledImage("AgentIcons/Nope") == nil)
        #expect(resolver.bundledImage("AgentIcons/../AppIcon") == nil)
        #expect(resolver.bundledImage("AgentIcons/Codex/../../AppIcon") == nil)
    }

    @Test func fixedSizeReachesTheNode() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => HStack([
            Text("both").fixedSize(),
            Text("one axis").fixedSize("horizontal"),
        ]))
        """)
        #expect(runtime.errorMessage == nil)
        let root = try! #require(runtime.store.rootId.flatMap { runtime.store.node($0) })
        let both = try! #require(runtime.store.node(root.children[0]))
        let horizontal = try! #require(runtime.store.node(root.children[1]))
        #expect(both.props["fixedSize"] == .bool(true))
        #expect(horizontal.props["fixedSize"] == .string("horizontal"))
    }

    @Test func fixedSizeAxesMapping() {
        #expect(dslFixedSizeAxes(.bool(true)).map { [$0.horizontal, $0.vertical] } == [true, true])
        #expect(dslFixedSizeAxes(.string("both")).map { [$0.horizontal, $0.vertical] } == [true, true])
        #expect(dslFixedSizeAxes(.string("horizontal")).map { [$0.horizontal, $0.vertical] } == [true, false])
        #expect(dslFixedSizeAxes(.string("vertical")).map { [$0.horizontal, $0.vertical] } == [false, true])
        #expect(dslFixedSizeAxes(.bool(false)) == nil)
        #expect(dslFixedSizeAxes(nil) == nil)
    }

    @Test func cursorPropReachesTheNode() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => Text("tap me").cursor("pointer"))
        """)
        let root = runtime.store.rootId.flatMap { runtime.store.node($0) }
        #expect(root?.string("cursor") == "pointer")
    }

    /// `.frame(() => ({ ... }))` used to be dropped silently: the runtime read
    /// the keys of the function object (none), so a live width never applied.
    @Test func frameAcceptsAReactiveSpec() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => Text("bar").frame(() => ({ width: (data.pct() ?? 0) * 2, height: 4 })))
        """)
        #expect(runtime.errorMessage == nil)
        let rootId = try! #require(runtime.store.rootId)
        #expect(runtime.store.node(rootId)?.double("width") == 0)
        #expect(runtime.store.node(rootId)?.double("height") == 4)
        runtime.updateData(key: "pct", value: .int(30))
        #expect(runtime.store.node(rootId)?.double("width") == 60)
        #expect(runtime.store.node(rootId)?.double("height") == 4)
    }

    @Test func reactivePropUpdatesOnlyOnDataChange() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => Text(() => "count: " + (data.count() ?? 0)))
        """)
        let rootId = try! #require(runtime.store.rootId)
        #expect(runtime.store.node(rootId)?.string("text") == "count: 0")
        runtime.updateData(key: "count", value: .int(5))
        #expect(runtime.store.node(rootId)?.string("text") == "count: 5")
        // An unrelated key leaves the prop untouched.
        runtime.updateData(key: "other", value: .string("x"))
        #expect(runtime.store.node(rootId)?.string("text") == "count: 5")
    }

    /// A selection change reruns every row's bound color; only the rows whose
    /// color actually flips may send an op. Re-sending the unchanged ones made
    /// one click cost an op per workspace row.
    @Test func reactivePropRerunWithSameValueSendsNoOp() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => ForEach(
            { items: () => data.items() ?? [], key: (w) => w.id },
            (w) => Text(() => w().title)
                .color(() => data.selected() === w().id ? "accent" : "secondary")
        ))
        """)
        #expect(runtime.errorMessage == nil)
        let rows: [SwiftValue] = (0..<50).map { i in
            .object(["id": .string("r\(i)"), "title": .string("Row \(i)")])
        }
        runtime.updateData(key: "items", value: .array(rows))
        runtime.updateData(key: "selected", value: .string("r0"))
        let rootId = try! #require(runtime.store.rootId)
        let children = try! #require(runtime.store.node(rootId)?.children)
        #expect(runtime.store.node(children[0])?.string("color") == "accent")

        let before = runtime.store.appliedOpCount
        runtime.updateData(key: "selected", value: .string("r1"))
        #expect(runtime.store.appliedOpCount - before == 2)
        #expect(runtime.store.node(children[0])?.string("color") == "secondary")
        #expect(runtime.store.node(children[1])?.string("color") == "accent")
        #expect(runtime.store.node(children[2])?.string("color") == "secondary")
    }

    /// Editing one row's content keeps the list's rows and order, so the list
    /// sends no `children` op; an identical data push sends nothing at all.
    @Test func listRerunWithSameOrderSendsNoChildrenOp() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => ForEach(
            { items: () => data.items() ?? [], key: (w) => w.id },
            (w) => Text(() => w().title)
        ))
        """)
        func items(_ firstTitle: String) -> SwiftValue {
            .array([
                .object(["id": .string("a"), "title": .string(firstTitle)]),
                .object(["id": .string("b"), "title": .string("B")]),
            ])
        }
        runtime.updateData(key: "items", value: items("A"))
        let rootId = try! #require(runtime.store.rootId)

        var before = runtime.store.appliedOpCount
        runtime.updateData(key: "items", value: items("A"))
        #expect(runtime.store.appliedOpCount - before == 0)

        before = runtime.store.appliedOpCount
        runtime.updateData(key: "items", value: items("A2"))
        #expect(runtime.store.appliedOpCount - before == 1)
        let first = try! #require(runtime.store.node(rootId)?.children.first)
        #expect(runtime.store.node(first)?.string("text") == "A2")

        // A reorder still reaches the host.
        before = runtime.store.appliedOpCount
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("b"), "title": .string("B")]),
            .object(["id": .string("a"), "title": .string("A2")]),
        ]))
        #expect(runtime.store.appliedOpCount - before == 1)
        #expect(runtime.store.node(rootId)?.children.last == first)
    }

    @Test func keyedReconcileKeepsRowIdentityAcrossReorder() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => ForEach(
            { items: () => data.items() ?? [], key: (w) => w.id },
            (w) => Text(() => w().title)
        ))
        """)
        let rootId = try! #require(runtime.store.rootId)
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("a"), "title": .string("A")]),
            .object(["id": .string("b"), "title": .string("B")]),
        ]))
        let before = try! #require(runtime.store.node(rootId)?.children)
        #expect(before.count == 2)

        // Reorder: identical node ids, swapped order (no remount).
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("b"), "title": .string("B")]),
            .object(["id": .string("a"), "title": .string("A")]),
        ]))
        let after = try! #require(runtime.store.node(rootId)?.children)
        #expect(after == before.reversed())

        // Removal disposes the row's nodes.
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("b"), "title": .string("B")]),
        ]))
        let remaining = try! #require(runtime.store.node(rootId)?.children)
        #expect(remaining.count == 1)
        #expect(runtime.store.node(before[0]) == nil)
    }

    @Test func rowContentUpdatesInPlace() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => ForEach(
            { items: () => data.items() ?? [], key: (w) => w.id },
            (w) => Text(() => w().title)
        ))
        """)
        let rootId = try! #require(runtime.store.rootId)
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("a"), "title": .string("old")]),
        ]))
        let rowId = try! #require(runtime.store.node(rootId)?.children.first)
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("a"), "title": .string("new")]),
        ]))
        #expect(runtime.store.node(rootId)?.children.first == rowId)
        #expect(runtime.store.node(rowId)?.string("text") == "new")
    }

    @Test func buttonTapRunsCmuxCommand() async {
        let runtime = SidebarJSRuntime()
        var captured: [ActionCommand] = []
        runtime.dispatch = SidebarActionDispatch { action in
            captured.append(contentsOf: action.commands)
        }
        runtime.start(source: """
        sidebar(() => Button("Select", () => cmux("workspace.select", { workspace_id: "w1" })))
        """)
        let rootId = try! #require(runtime.store.rootId)
        runtime.dispatchEvent(nodeId: rootId, event: "tap")
        await pumpActions()
        #expect(captured == [.cmux(method: "workspace.select", params: ["workspace_id": "w1"])])
    }

    @Test func reorderableCarriesItemKeysAndMoveHandler() async {
        let runtime = SidebarJSRuntime()
        var captured: [ActionCommand] = []
        runtime.dispatch = SidebarActionDispatch { action in
            captured.append(contentsOf: action.commands)
        }
        runtime.start(source: """
        sidebar(() => Reorderable(
            {
                items: () => data.items() ?? [],
                key: (w) => w.id,
                onMove: (id, index) => cmux("workspace.reorder", { workspace_id: id, index: index }),
            },
            (w) => Text(() => w().title)
        ))
        """)
        let rootId = try! #require(runtime.store.rootId)
        runtime.updateData(key: "items", value: .array([
            .object(["id": .string("a"), "title": .string("A")]),
            .object(["id": .string("b"), "title": .string("B")]),
        ]))
        #expect(runtime.store.node(rootId)?.string("itemKeys") == #"["a","b"]"#)
        runtime.dispatchEvent(nodeId: rootId, event: "move", payload: ["id": "a", "index": 1])
        await pumpActions()
        #expect(captured == [.cmux(method: "workspace.reorder", params: ["workspace_id": "a", "index": "1"])])
    }

    @Test func reorderableDragFeedbackUpdatesReactiveRowsAndClears() throws {
        let runtime = SidebarJSRuntime()
        #expect(runtime.start(source: """
        const [drag, setDrag] = signal(null);
        sidebar(() => Reorderable({
            items: [{ id: "a" }, { id: "b" }],
            key: w => w.id,
            onDragChange: setDrag,
        }, w => Text(() => drag() ? drag().id + ":" + drag().index + ":" + drag().side + ":" + drag().block : "idle")))
        """))
        let root = try #require(runtime.store.rootId)
        let row = try #require(runtime.store.node(root)?.children.first)
        #expect(runtime.store.node(row)?.string("text") == "idle")
        runtime.dispatchEvent(nodeId: root, event: "dragChange", payload: [
            "id": "a", "index": 1, "side": "above", "block": false,
        ])
        #expect(runtime.store.node(row)?.string("text") ==
            "a:1:above:false")
        runtime.dispatchEvent(nodeId: root, event: "dragChange", payload: [
            "id": "a", "index": 1, "side": "below", "block": true,
        ])
        #expect(runtime.store.node(row)?.string("text") ==
            "a:1:below:true")
        runtime.dispatchEvent(nodeId: root, event: "dragChange", payload: [:])
        #expect(runtime.store.node(row)?.string("text") == "idle")
        #expect(runtime.store.node(root)?.children.first == row)
        #expect(runtime.errorMessage == nil)
    }

    @Test func removingReorderableClearsFeedbackOutsideItsScope() throws {
        let runtime = SidebarJSRuntime()
        #expect(runtime.start(source: """
        const [drag, setDrag] = signal(null);
        sidebar(() => VStack({}, [
            Text(() => drag() ? drag().id : "idle"),
            ForEach({ items: () => data.sections() ?? ["one"] }, () =>
                Reorderable({ items: ["a", "b"], onDragChange: setDrag }, w => Text(w)))
        ]))
        """))
        let root = try #require(runtime.store.rootId)
        let children = try #require(runtime.store.node(root)?.children)
        let list = try #require(runtime.store.node(children[1])?.children.first)
        runtime.dispatchEvent(nodeId: list, event: "dragChange", payload: [
            "id": "a", "index": 1, "side": "above", "block": false,
        ])
        #expect(runtime.store.node(children[0])?.string("text") == "a")
        runtime.updateData(key: "sections", value: .array([]))
        #expect(runtime.store.node(children[0])?.string("text") == "idle")
        #expect(runtime.errorMessage == nil)
    }

    @Test func contextMenuAttachesAsMenuChild() async {
        let runtime = SidebarJSRuntime()
        var captured: [ActionCommand] = []
        runtime.dispatch = SidebarActionDispatch { action in
            captured.append(contentsOf: action.commands)
        }
        runtime.start(source: """
        sidebar(() =>
          Text("row").contextMenu([
            Button("Pin", () => cmux("workspace.action", { action: "pin", workspace_id: "w1" })),
            Divider(),
            Menu("Move", [Button("Up", () => cmux("workspace.action", { action: "move_up" }))]),
          ])
        )
        """)
        let rootId = try! #require(runtime.store.rootId)
        let root = try! #require(runtime.store.node(rootId))
        #expect(root.type == "text")
        let menuId = try! #require(root.children.first)
        let menu = try! #require(runtime.store.node(menuId))
        #expect(menu.type == "contextMenu")
        #expect(menu.children.count == 3)
        // Menu item taps dispatch like any button.
        runtime.dispatchEvent(nodeId: menu.children[0], event: "tap")
        await pumpActions()
        #expect(captured == [.cmux(method: "workspace.action", params: ["action": "pin", "workspace_id": "w1"])])
        // Submenu node carries its title and item.
        let submenu = try! #require(runtime.store.node(menu.children[2]))
        #expect(submenu.type == "menu")
        #expect(submenu.string("text") == "Move")
    }

    @Test func textFieldEditEventFiresLive() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        const [q, setQ] = signal("");
        sidebar(() => VStack({}, [
            TextField("", { autofocus: false, onEdit: (t) => setQ(t) }),
            Text(() => "q:" + q()),
        ]))
        """)
        let rootId = try! #require(runtime.store.rootId)
        let root = try! #require(runtime.store.node(rootId))
        let fieldId = try! #require(root.children.first)
        let labelId = try! #require(root.children.dropFirst().first)
        #expect(runtime.store.node(fieldId)?.props["autofocus"] == .bool(false))
        runtime.dispatchEvent(nodeId: fieldId, event: "edit", payload: ["text": "se"])
        #expect(runtime.store.node(labelId)?.string("text") == "q:se")
        runtime.dispatchEvent(nodeId: fieldId, event: "edit", payload: ["text": "sess"])
        #expect(runtime.store.node(labelId)?.string("text") == "q:sess")
    }

    @Test func authorSignalsDriveBindings() {
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        const [open, setOpen] = signal(false);
        sidebar(() => Text(() => (open() ? "open" : "closed")).onTap(() => setOpen(!open())))
        """)
        let rootId = try! #require(runtime.store.rootId)
        #expect(runtime.store.node(rootId)?.string("text") == "closed")
        runtime.dispatchEvent(nodeId: rootId, event: "tap")
        #expect(runtime.store.node(rootId)?.string("text") == "open")
    }

    @Test func numericPropsWithValueOneStayNumeric() {
        // Regression: NSNumber(1) bridges to Bool via `as?`, which turned
        // lineLimit(1)/opacity(1) into booleans and silently dropped them.
        let runtime = SidebarJSRuntime()
        runtime.start(source: """
        sidebar(() => Text("t").lineLimit(1).opacity(1).padding(0).rotation(90).fade(30).marquee())
        """)
        let rootId = try! #require(runtime.store.rootId)
        let node = try! #require(runtime.store.node(rootId))
        #expect(node.props["lineLimit"] == .number(1))
        #expect(node.props["opacity"] == .number(1))
        #expect(node.props["padding"] == .number(0))
        #expect(node.props["rotation"] == .number(90))
        #expect(node.props["fade"] == .number(30))
        // Bare `.marquee()` defaults to true (delay comes from the host).
        #expect(node.props["marquee"] == .bool(true))
        // Booleans still decode as booleans.
        #expect(node.props["tappable"] == nil)
    }

    @Test func programErrorSurfacesWithLine() {
        let runtime = SidebarJSRuntime()
        let ok = runtime.start(source: "sidebar(() => notAFunction())")
        #expect(!ok)
        #expect(runtime.errorMessage?.contains("line") == true)
    }

    @Test func missingRootIsAnError() {
        let runtime = SidebarJSRuntime()
        let ok = runtime.start(source: "const x = 1")
        #expect(!ok)
        #expect(runtime.errorMessage != nil)
    }

    @Test func validateAcceptsGoodProgramAndRejectsBadOne() {
        #expect(SidebarJSRuntime.validate(
            source: "sidebar(() => Text(\"ok\"))",
            state: CustomSidebarValidator.defaultDataContext
        ) == nil)
        #expect(SidebarJSRuntime.validate(
            source: "sidebar(() => missing())",
            state: [:]
        ) != nil)
    }

    @Test func watchdogTerminatesRunawayProgram() {
        // The hard limit resolves a non-public JSC symbol; skip when absent
        // (the test would otherwise hang forever).
        guard JSWatchdog.install(on: JSContextHolder.make(), seconds: 0.05) else { return }
        let message = SidebarJSRuntime.validate(source: "while (true) {}", state: [:])
        #expect(message != nil)
    }
}

import JavaScriptCore

enum JSContextHolder {
    static func make() -> JSContext { JSContext()! }
}
