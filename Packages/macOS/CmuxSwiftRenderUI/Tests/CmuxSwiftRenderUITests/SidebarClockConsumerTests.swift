import CmuxSwiftRender
import Foundation
import Testing
@testable import CmuxSwiftRenderUI

@Suite("Renderer-owned sidebar clocks")
@MainActor
struct SidebarClockConsumerTests {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    @Test func unusedGetterCaptureDoesNotStartClock() {
        let engine = JSSidebarEngine()
        defer { engine.stopClock() }
        engine.sync(source: """
        // Mentioning data.clock() does not execute it.
        const unusedGetter = data.clock;
        sidebar(() => Text("clock"));
        """, dataContext: [:], dispatch: .noop)
        #expect(engine.errorMessage == nil)
        #expect(!engine.isClockRunning)
        #expect(engine.store?.rootId.flatMap { engine.store?.node($0)?.string("text") } == "clock")
    }

    @Test func actualGetterAliasesAndConditionalConsumers() {
        let runtime = SidebarJSRuntime()
        let ok = runtime.start(source: """
        const readClock = data["cl" + "ock"];
        sidebar(() => Text(() => data.showClock() ? readClock().time : "off"));
        """, initialData: [
            "showClock": .bool(false),
            "clock": SwiftValue.sidebarClock(now: Date(timeIntervalSince1970: 0), calendar: calendar),
        ])
        #expect(ok)
        #expect(!runtime.readDataKeys.contains("clock"))
        #expect(!runtime.activeDataKeys.contains("clock"))
        runtime.updateData(key: "showClock", value: .bool(true))
        #expect(runtime.readDataKeys.contains("clock"))
        #expect(runtime.activeDataKeys.contains("clock"))
        let root = runtime.store.rootId!
        #expect(runtime.store.node(root)?.string("text") == "00:00:00")
        runtime.updateData(key: "showClock", value: .bool(false))
        #expect(runtime.readDataKeys.contains("clock"))
        #expect(!runtime.activeDataKeys.contains("clock"))
        #expect(runtime.store.node(root)?.string("text") == "off")
    }

    @Test func validationSeedsClockAndWorkspaceDataBeforeAuthoredSource() {
        let source = """
        const initialTitle = data.clock().time + ' rows ' + data.workspaces().length;
        sidebar(() => Text(initialTitle));
        """
        let state: [String: SwiftValue] = ["workspaces": .array([.string("one")])]
        #expect(SidebarJSRuntime.validate(source: source, state: state) == nil)
        let runtime = SidebarJSRuntime()
        var initialData = state
        initialData["clock"] = SwiftValue.sidebarClock(now: Date(timeIntervalSince1970: 0), calendar: calendar)
        #expect(runtime.start(source: source, initialData: initialData))
        #expect(runtime.store.rootId.flatMap { runtime.store.node($0)?.string("text") } == "00:00:00 rows 1")
    }

    @Test func conditionalClockStartsAndStopsWithoutSourceReload() {
        let source = "sidebar(() => Text(() => data.showClock() ? data.clock().time : 'off'));"
        let engine = JSSidebarEngine()
        defer { engine.stopClock() }
        engine.sync(source: source, dataContext: ["showClock": .bool(false)], dispatch: .noop)
        #expect(!engine.isClockRunning)
        engine.sync(source: source, dataContext: ["showClock": .bool(true)], dispatch: .noop)
        #expect(engine.isClockRunning)
        engine.sync(source: source, dataContext: ["showClock": .bool(false)], dispatch: .noop)
        #expect(!engine.isClockRunning)
    }

    @Test func clockTickKeepsWorkspaceEffectsAndSceneIdentity() throws {
        let engine = JSSidebarEngine()
        defer { engine.stopClock() }
        engine.sync(source: """
        let workspaceReads = 0;
        sidebar(() => VStack([
            Text(() => 'reads ' + (++workspaceReads) + ' rows ' + data.workspaces().length),
            Text(() => String(data.clock().epoch)),
        ]));
        """, dataContext: [
            "workspaces": .array([.string("one"), .string("two")]),
            "clock": .string("stale host value must not replace the renderer clock"),
        ], dispatch: .noop)
        #expect(engine.errorMessage == nil)
        let store = try #require(engine.store)
        let rootID = try #require(store.rootId)
        let children = try #require(store.node(rootID)?.children)
        #expect(children.count == 2)
        #expect(store.node(children[0])?.string("text") == "reads 1 rows 2")
        engine.tickClock(now: Date(timeIntervalSince1970: 123), calendar: calendar)
        #expect(store.node(children[1])?.string("text") == "123")
        engine.tickClock(now: Date(timeIntervalSince1970: 456), calendar: calendar)
        #expect(store.node(children[1])?.string("text") == "456")
        #expect(store.rootId == rootID)
        #expect(store.node(rootID)?.children == children)
        #expect(store.node(children[0])?.string("text") == "reads 1 rows 2")
        engine.stopClock()
        #expect(!engine.isClockRunning)
        engine.resumeClock()
        #expect(engine.isClockRunning)
    }

    @Test func brokenJavaScriptReloadKeepsLastGoodClockUntilValidReplacement() throws {
        let engine = JSSidebarEngine()
        defer { engine.stopClock() }
        engine.sync(source: "sidebar(() => Text(() => String(data.clock().epoch)));",
                    dataContext: [:], dispatch: .noop)
        let root = try #require(engine.rootId)
        engine.sync(source: "throw new Error('mid-edit');", dataContext: [:], dispatch: .noop)
        #expect(engine.errorMessage == nil)
        #expect(engine.rootId == root)
        #expect(engine.isClockRunning)
        engine.tickClock(now: Date(timeIntervalSince1970: 99), calendar: calendar)
        #expect(engine.store?.node(root)?.string("text") == "99")
        engine.sync(source: "sidebar(() => Text('static'));", dataContext: [:], dispatch: .noop)
        #expect(!engine.isClockRunning)
        #expect(engine.rootId.flatMap { engine.store?.node($0)?.string("text") } == "static")
    }

    @Test func swiftLastGoodDependenciesAndClockSurviveRejectedSource() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-clock-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("clock.swift")
        let good = "Text(clock.time)"
        let bad = "notAView()"
        try good.write(to: file, atomically: true, encoding: .utf8)
        let interpreter = RecordingClockInterpreter()
        let model = CustomSidebarModel(fileURL: file, interpreter: interpreter)
        model.reload()
        await model.renderSwift(dataContext: [:], now: Date(timeIntervalSince1970: 0), calendar: calendar)
        #expect(model.swiftRender?.text == "00:00:00")
        #expect(model.readsClock)
        try bad.write(to: file, atomically: true, encoding: .utf8)
        model.reload()
        await model.renderSwift(dataContext: [:], now: Date(timeIntervalSince1970: 60), calendar: calendar)
        #expect(model.swiftRender?.text == "00:01:00")
        #expect(model.readsClock)
        await model.renderSwift(dataContext: [:], now: Date(timeIntervalSince1970: 120),
                                calendar: calendar, clockOnly: true)
        #expect(model.swiftRender?.text == "00:02:00")
        let sources = await interpreter.sources
        #expect(sources == [good, bad, good, good])
        try "Text(\"static\")".write(to: file, atomically: true, encoding: .utf8)
        model.reload()
        await model.renderSwift(dataContext: [:])
        #expect(model.swiftRender?.text == "static")
        #expect(!model.readsClock)
    }

    @Test func swiftConditionalReadChangesClockPolicy() async {
        let model = CustomSidebarModel(
            fileURL: URL(fileURLWithPath: "/unused/sidebar.swift"),
            sourceOverride: "VStack { if showClock { Text(clock.time) } else { Text(\"off\") } }"
        )
        model.reload()
        await model.renderSwift(dataContext: ["showClock": .bool(false)])
        #expect(!model.readsClock)
        await model.renderSwift(dataContext: ["showClock": .bool(true)])
        #expect(model.readsClock)
        await model.renderSwift(dataContext: ["showClock": .bool(false)])
        #expect(!model.readsClock)
        #expect(model.swiftRender?.children.first?.text == "off")
    }
}

private actor RecordingClockInterpreter: SidebarInterpreting {
    private(set) var sources: [String] = []

    func render(source: String, state: [String: SwiftValue]) async -> RenderNode? {
        await renderWithDependencies(source: source, state: state).node
    }

    func renderWithDependencies(source: String, state: [String: SwiftValue]) async -> SidebarRenderResult {
        sources.append(source)
        return SwiftViewInterpreter().evaluateWithDependencies(source, state: state)
    }
}
