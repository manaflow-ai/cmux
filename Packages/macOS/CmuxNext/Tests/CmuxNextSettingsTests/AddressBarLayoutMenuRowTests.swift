import AppKit
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import Testing

/// "Search Bar Layout" in the tab bar's empty-area menu (``AddressBarLayoutMenuRow``): it sits above the vertical tabs
/// rows (Lucas 2026-12-04: "order this above turn on vertical tabs"), and its submenu shows the two layouts, the one
/// in effect checked. A choice writes that layout.
@MainActor @Suite(.serialized) struct AddressBarLayoutMenuRowTests {
    static let title = "Search Bar Layout"

    /// The tab bar's menu as the app makes it, with every row shown.
    static func tabBarMenu() -> NSMenu {
        let registry = ActionRegistry.standard()
        registry.context = ActionContext(rawValue: .max)
        return registry.makeTabStripMenu(target: ActionTargetRef(kind: .pane, id: "p1"))
    }

    static func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "—" : $0.title } }

    static func row(written: @escaping (OmnibarPlacement) -> Void = { _ in }, managed: Bool = false) -> AddressBarLayoutMenuRow {
        AddressBarLayoutMenuRow(isManaged: { managed }, write: written)
    }

    static func choose(_ item: NSMenuItem) { _ = (item.target as AnyObject?)?.perform(item.action, with: item) }

    @Test func theRowSitsAboveTheVerticalTabsRowsAndWritesTheChosenLayout() throws {
        DesignSettings.shared.browserAddressBarLayout = .separate
        defer { DesignSettings.shared.browserAddressBarLayout = .separate }
        var written: [OmnibarPlacement] = []
        let plain = Self.tabBarMenu()
        let first = try #require(plain.items.firstIndex { ActionRegistry.menuRun(of: $0)?.id.rawValue.hasPrefix("tabs.verticalTabs.") == true })
        let menu = Self.row(written: { written.append($0) }).add(to: Self.tabBarMenu())
        let titles = Self.titles(menu)
        #expect(titles[first] == Self.title && titles[first + 1] == Self.titles(plain)[first], "above the first vertical tabs row: \(titles)")
        #expect(titles.enumerated().filter { $0.offset != first }.map(\.element) == Self.titles(plain), "no other row moved")
        let row = menu.items[first]
        #expect(row.image != nil, "an icon, as the rows below it")
        #expect(row.action == nil, "the row opens its choices and does nothing else")
        let choices = try #require(row.submenu?.items)
        #expect(choices.map(\.title) == ["Separate", "Compact"] && choices.map(\.state) == [.on, .off])
        #expect(choices.allSatisfy { ($0.target as? AddressBarLayoutMenuRow)?.validateMenuItem($0) == true }, "the choices keep their target after the row's maker is gone")
        Self.choose(choices[0])
        #expect(written.isEmpty, "the layout in effect writes nothing")
        Self.choose(choices[1])
        #expect(written == [.compact])

        DesignSettings.shared.browserAddressBarLayout = .compact
        let checked = try #require(Self.row(written: { written.append($0) }).add(to: Self.tabBarMenu()).items.first { $0.title == Self.title }?.submenu?.items)
        #expect(checked.map(\.state) == [.off, .on])
        Self.choose(checked[0])
        #expect(written == [.compact, .separate])
    }

    /// The address field's right-click menu takes the row alone: no icon (its own rows show none), the same choices.
    @Test func theRowAloneHasNoIconAndWritesTheChosenLayout() throws {
        DesignSettings.shared.browserAddressBarLayout = .compact
        defer { DesignSettings.shared.browserAddressBarLayout = .separate }
        var written: [OmnibarPlacement] = []
        let row = Self.row(written: { written.append($0) }).item(icon: false)
        #expect(row.title == Self.title && row.image == nil && row.action == nil)
        let choices = try #require(row.submenu?.items)
        #expect(choices.map(\.title) == ["Separate", "Compact"] && choices.map(\.state) == [.off, .on])
        Self.choose(choices[0])
        #expect(written == [.separate])
        #expect(AddressBarLayoutMenuRow.item(settings: nil) == nil, "no settings to write: no row")
    }

    @Test func aLayoutAnAdministratorSetTakesNoClick() throws {
        let menu = Self.row(managed: true).add(to: Self.tabBarMenu())
        let choices = try #require(menu.items.first { $0.title == Self.title }?.submenu?.items)
        #expect(choices.count == 2 && choices.allSatisfy { ($0.target as? AddressBarLayoutMenuRow)?.validateMenuItem($0) == false })
    }

    /// A pane with no tab bar hides the vertical tabs rows: its menu gets no layout row. A group that shows no icons
    /// (`experiments.menuStyleV2` drops them in a mixed group) gets a row with none.
    @Test func theRowFollowsTheVerticalTabsRows() throws {
        let none = NSMenu()
        none.addItem(NSMenuItem(title: "New Tab", action: nil, keyEquivalent: ""))
        #expect(Self.titles(Self.row().add(to: none)) == ["New Tab"])
        #expect(Self.titles(AddressBarLayoutMenuRow.add(to: none, settings: nil)) == ["New Tab"], "no settings to write: no row")

        let menu = Self.tabBarMenu()
        for item in menu.items { item.image = nil }
        let row = try #require(Self.row().add(to: menu).items.first { $0.title == Self.title })
        #expect(row.image == nil)
    }
}
