import AppKit
@testable import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextPages
import Testing

/// "make it possible to open chrome devtools in chat ui itself" (Lawrence, 2026-11-07): the agent
/// chat's right-click menu reaches the page's developer tools (Inspect Element) while they are on.
/// "get rid of right click point at element" (Lawrence, 2026-12-03): the UI pointer picker has no
/// row in this menu (the command palette starts it), so Inspect Element is a plain row of its own.
@Suite(.serialized)
@MainActor
struct AgentPaneDevToolsMenuTests {
    static let webKitInspect = "WKMenuItemIdentifierInspectElement"

    /// WebKit's menu with its Copy and Inspect Element items, as WebKit gives it to the pane.
    static func webKitMenu() -> NSMenu {
        _ = NSApplication.shared
        let menu = NSMenu()
        for (identifier, title) in [("WKMenuItemIdentifierCopy", "Copy"), (webKitInspect, "Inspect Element")] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(item)
        }
        return menu
    }

    static func rebuilt(devTools: Bool, appRow: Bool = false) -> NSMenu {
        let menu = webKitMenu()
        AgentPaneContextMenu.rebuild(menu, target: nil, devTools: devTools, scope: ThemeScope.app.fullStrength,
                                     actions: .init(copy: { _ in }, fork: { _ in }, inspectWithDevTools: appRow ? {} : nil))
        return menu
    }

    /// The rows that inspect: the app's developer tools' and WebKit's own.
    static func inspectRows(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.filter { $0.identifier == PageDeveloperTools.itemIdentifier || $0.identifier?.rawValue == webKitInspect }
    }

    @Test func noConfigurationShowsPointAtElement() {
        for devTools in [true, false] {
            for appRow in [true, false] {
                let titles = Self.rebuilt(devTools: devTools, appRow: appRow).items.map(\.title)
                #expect(!titles.contains { $0.hasPrefix("Point at Element") }, "devTools \(devTools) appRow \(appRow): \(titles)")
            }
        }
    }

    /// "get rid of point at element" (Lawrence, 2026-12-03, on a message's "…" menu): no menu the pane builds (empty
    /// space, a reply's or a prompt's "…" or right-click menu, selected text) shows it, and no separator is left at
    /// either end or doubled where it was.
    @Test func noMessageOrSelectionMenuShowsPointAtElement() {
        let reply = AgentPaneMessageTarget(text: "Done.", markdown: "Done.", replyTime: "4:51 PM", forkSeq: 3, sideChat: true)
        let prompt = AgentPaneMessageTarget(text: "fix it", retryRowId: "r1")
        for target in [nil, reply, prompt] as [AgentPaneMessageTarget?] {
            for selection in [nil, "some text"] as [String?] {
                for devTools in [true, false] {
                    let menu = Self.webKitMenu()
                    AgentPaneContextMenu.rebuild(menu, target: target, selection: selection, devTools: devTools,
                                                 scope: ThemeScope.app.fullStrength,
                                                 actions: .init(copy: { _ in }, fork: { _ in }, inspectWithDevTools: {}))
                    let titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
                    #expect(!titles.contains { $0.hasPrefix("Point at Element") }, "\(titles)")
                    #expect(titles.first != "-" && titles.last != "-", "\(titles)")
                    #expect(!zip(titles, titles.dropFirst()).contains { $0 == "-" && $1 == "-" }, "\(titles)")
                }
            }
        }
    }

    @Test func withDeveloperToolsOnInspectElementIsItsOwnRow() {
        for appRow in [true, false] {
            let menu = Self.rebuilt(devTools: true, appRow: appRow)
            let rows = Self.inspectRows(menu)
            #expect(rows.map(\.title) == ["Inspect Element"], "\(menu.items.map(\.title))")
            #expect(!menu.items.contains { $0.isAlternate }, "\(menu.items.map(\.title))")
        }
    }

    @Test func withDeveloperToolsOffNoInspectRowShows() {
        for appRow in [true, false] {
            let menu = Self.rebuilt(devTools: false, appRow: appRow)
            #expect(Self.inspectRows(menu).isEmpty, "\(menu.items.map(\.title))")
        }
    }

    /// With the app's developer tools (``PageDeveloperTools``), the row is the app's own, in either
    /// engine (a Chromium chat's menu has no WebKit item): one Inspect Element that opens them.
    @Test func theDeveloperToolsRowRunsTheAppsInspector() throws {
        let menu = Self.webKitMenu()
        var ran = 0
        AgentPaneContextMenu.rebuild(menu, target: nil, devTools: true, scope: ThemeScope.app.fullStrength,
                                     actions: .init(copy: { _ in }, fork: { _ in }, inspectWithDevTools: { ran += 1 }))
        #expect(!menu.items.contains { $0.identifier?.rawValue == Self.webKitInspect })
        let rows = menu.items.filter { $0.identifier == PageDeveloperTools.itemIdentifier }
        let row = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(row.title == PageDeveloperTools.title)
        #expect(!row.isAlternate && row.keyEquivalentModifierMask.isEmpty)
        _ = (row.target as? NSObject)?.perform(row.action)
        #expect(ran == 1)
    }

    @Test func aChromiumChatMenuWithoutWebKitItemsStillOffersIt() {
        _ = NSApplication.shared
        let menu = NSMenu()
        AgentPaneContextMenu.rebuild(menu, target: nil, devTools: true, scope: ThemeScope.app.fullStrength,
                                     actions: .init(copy: { _ in }, fork: { _ in }, inspectWithDevTools: {}))
        #expect(menu.items.map(\.title).contains(PageDeveloperTools.title))
    }
}
