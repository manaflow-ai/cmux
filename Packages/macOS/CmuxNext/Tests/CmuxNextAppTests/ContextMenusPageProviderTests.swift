import CmuxNextActions
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import CmuxNextSettingsWindow
import Foundation
import Testing

/// Settings > Menus' page route: the host lists carry every menu's rows and arrangement, a save
/// writes cmux.json `contextMenus` and reaches the menus, a layout equal to the generated menu
/// saves as none (so later app rows reach it), and only the person's click on Settings writes.
@MainActor @Suite(.serialized) struct ContextMenusPageProviderTests {
    private static let click = PageCallContext(page: "cmux.settings", userGesture: true)

    private static func route() async throws -> (ContextMenusPageProvider, ActionRegistry, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-menus-route-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data("{}".utf8).write(to: url)
        let registry = ActionRegistry.standard()
        let settings = SettingsController(writer: TestSettingsWriter(), registry: registry, design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return (ContextMenusPageProvider { ContextMenusSettingsPage(registry: registry, settings: settings) }, registry, home)
    }

    private static func menu(_ route: ContextMenusPageProvider, _ id: String) -> JSONValue? {
        route.hostJSON["menus"]?.arrayValue?.first { $0["id"]?.stringValue == id }
    }

    @Test func theHostListsDescribeEveryMenu() async throws {
        let (route, _, home) = try await Self.route()
        defer { try? FileManager.default.removeItem(at: home) }
        // Customize Menu… is off until the person turns it on (QuietChromeDefaultsTests).
        #expect(route.hostJSON["show_customize_item"] == false)
        let workspace = try #require(Self.menu(route, "workspaceRow"))
        #expect(workspace["title"] == "Workspace")
        #expect(workspace["customized"] == false)
        #expect(workspace["layout"] == workspace["generated"])
        let rename = workspace["rows"]?.arrayValue?.first { $0["key"] == "renameWorkspace" }
        #expect(rename?["home"] == .null)
        #expect(rename?["kind"] == "item")
    }

    @Test func aSaveArrangesTheMenuAndTheGeneratedLayoutSavesAsNone() async throws {
        let (route, registry, home) = try await Self.route()
        defer { try? FileManager.default.removeItem(at: home) }
        let generated = try #require(Self.menu(route, "workspaceRow")?["generated"])
        var items = try #require(generated["items"]?.arrayValue)
        items.removeAll { $0 == "workspace.duplicate" }
        // Rename goes into a submenu of the person's.
        items.removeAll { $0 == "renameWorkspace" }
        items.insert(["key": "group:mine", "title": "Mine", "items": ["renameWorkspace"]], at: 0)
        let layout: JSONValue = ["items": .array(items), "hidden": ["workspace.duplicate"]]
        _ = try await route.call(ContextMenusPageProvider.prefix + "set", params: ["menu": "workspaceRow", "layout": layout], context: Self.click)
        #expect(registry.contextMenuLayouts[.workspaceRow]?.hidden == ["workspace.duplicate"])
        #expect(registry.contextMenuLayouts[.workspaceRow]?.items.first == .folder(key: "group:mine", title: "Mine", items: [.item("renameWorkspace")]))
        #expect(Self.menu(route, "workspaceRow")?["customized"] == true)
        #expect(!ContextMenuCatalog.shared.referencedIDs(registry.contextMenuEntries(for: .workspaceRow)).contains("workspace.duplicate"))

        // Saving the generated arrangement is Reset.
        _ = try await route.call(ContextMenusPageProvider.prefix + "set", params: ["menu": "workspaceRow", "layout": generated], context: Self.click)
        #expect(registry.contextMenuLayouts[.workspaceRow] == nil)
        _ = try await route.call(ContextMenusPageProvider.prefix + "show_item", params: ["show": true], context: Self.click)
        #expect(route.hostJSON["show_customize_item"] == true)
    }

    /// A row of the person's own action (cmux.json `actions`) is a row like the others here: listed with its
    /// title, and moved, hidden or left alone by a save. No save takes it out, also while it is not registered.
    @Test func aSaveKeepsARowOfAnOwnAction() async throws {
        let (route, registry, home) = try await Self.route()
        defer { try? FileManager.default.removeItem(at: home) }
        let own = "cmuxConfig.run-tests"
        func save(_ items: [JSONValue], hidden: [JSONValue] = []) async throws {
            _ = try await route.call(ContextMenusPageProvider.prefix + "set",
                                     params: ["menu": "newTab", "layout": ["items": .array(items), "hidden": .array(hidden)]], context: Self.click)
        }
        func listed() -> JSONValue? { Self.menu(route, "newTab")?["rows"]?.arrayValue?.first { $0["key"]?.stringValue == own } }
        #expect(listed() == nil)
        try await save(["newSurface", .string(own)])
        #expect(registry.contextMenuLayouts[.newTab]?.items.prefix(2) == [.item("newSurface"), .item(own)])
        #expect(listed()?["title"] == "run-tests")
        registry.register(Action(id: ActionID(rawValue: own), title: "Run Tests") {})
        #expect(listed()?["title"] == "Run Tests")
        #expect(listed()?["home"] == .null)

        // Another row moves to the top: the page sends the whole arrangement it was given, the own row in it.
        var items = try #require(Self.menu(route, "newTab")?["layout"]?["items"]?.arrayValue)
        items.removeAll { $0 == "home.tab" }
        registry.unbind(ActionID(rawValue: own))
        try await save(["home.tab"] + items)
        #expect(registry.contextMenuLayouts[.newTab]?.items.prefix(3) == [.item("home.tab"), .item("newSurface"), .item(own)])
        // Hidden, it keeps its place and leaves the menu.
        registry.register(Action(id: ActionID(rawValue: own), title: "Run Tests") {})
        #expect(registry.contextMenuEntries(for: .newTab).contains(.action(ActionID(rawValue: own))))
        try await save(["home.tab"] + items, hidden: [.string(own)])
        #expect(registry.contextMenuLayouts[.newTab]?.items.contains(.item(own)) == true)
        #expect(!registry.contextMenuEntries(for: .newTab).contains(.action(ActionID(rawValue: own))))
    }

    /// A row's icon is `symbol/<name>` on the Settings page: the page serves that prefix (a 404
    /// before, so every row drew without its icon) and the name draws as a PNG.
    @Test func rowIconsAreServedOnTheSettingsPage() async throws {
        #expect(PageDescriptor.settings.dynamicPrefixes.contains(MenuSymbolImages.prefix))
        let png = try #require(await MenuSymbolImages().png("pencil"))
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(await MenuSymbolImages().png("../etc/passwd") == nil)
        #expect(await MenuSymbolImages().png("no.such.symbol.anywhere") == nil)
    }

    @Test func onlyThePersonsClickOnSettingsWrites() async throws {
        let (route, registry, home) = try await Self.route()
        defer { try? FileManager.default.removeItem(at: home) }
        let params: JSONValue = ["menu": "tab", "layout": ["items": ["closeTab"]]]
        for context in [PageCallContext(page: "cmux.settings"), PageCallContext(page: "cmux.history", userGesture: true)] {
            await #expect(throws: PageError.self) {
                _ = try await route.call(ContextMenusPageProvider.prefix + "set", params: params, context: context)
            }
        }
        await #expect(throws: PageError.self) {
            _ = try await route.call(ContextMenusPageProvider.prefix + "set", params: ["menu": "nope", "layout": .null], context: Self.click)
        }
        await #expect(throws: PageError.self) {
            _ = try await route.call(ContextMenusPageProvider.prefix + "set", params: ["menu": "tab", "layout": ["items": "closeTab"]], context: Self.click)
        }
        #expect(registry.contextMenuLayouts.isEmpty)
    }
    /// 2026-11-16, Settings opens late: every Settings open (and every host-lists watch event) built
    /// all 35 menus' rows, layouts and JSON again on the main thread, 8-19 ms a record in 2-3 records
    /// per open on cmux-lawrence-2 (`debug.hangs`: ContextMenuLayout.generatedOrder, menuJSON). Read
    /// again with nothing changed, the host lists' menus come back at once; a save still shows
    /// (aSaveArrangesTheMenuAndTheGeneratedLayoutSavesAsNone).
    @Test func anUnchangedReadDoesNotBuildTheMenusAgain() async throws {
        let (route, registry, home) = try await Self.route()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = ContextMenuCatalog.shared.entries(for: .workspaceRow) // the catalog, built once per process
        _ = registry.showsCustomizeMenuItem
        let clock = ContinuousClock()
        var built = JSONValue.null
        let first = clock.measure { built = route.hostJSON }
        var again = JSONValue.null
        let second = clock.measure { again = route.hostJSON }
        #expect(again == built)
        #expect(second * 5 < first, "an unchanged read built the menus again: \(second) after \(first)")
    }
}
