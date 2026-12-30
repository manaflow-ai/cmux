@testable import CmuxNextActions
import Testing

/// A person's own action (cmux.json `actions`, registered as `cmuxConfig.<name>`) as a row of a menu
/// layout: it shows where the person put it while the action exists, in no menu they did not put it
/// in, and keeps its place in the layout while the action is gone.
@MainActor
struct ContextMenuOwnActionsTests {
    private let own = "cmuxConfig.run-tests"
    private var ownEntry: ContextMenuEntry { .action(ActionID(rawValue: own)) }
    private let generated: [ContextMenuEntry] = [.action("a"), .action("b"), .separator, .action("c"), .action("d")]

    private func drawn(_ layout: ContextMenuLayout, exists: Bool = true) -> [ContextMenuEntry] {
        layout.applied(to: generated) { [own] in exists && $0 == own }
    }

    @Test func anOwnRowShowsWhereThePersonPutIt() {
        let first = ContextMenuLayout(items: [.item(own), .item("a"), .item("b"), .separator, .item("c"), .item("d")])
        #expect(drawn(first) == [ownEntry] + generated)
        let inside = ContextMenuLayout(items: [.item("a"), .folder(key: "group:mine", title: "Mine", items: [.item(own), .item("b")]),
                                               .separator, .item("c"), .item("d")])
        #expect(drawn(inside) == [.action("a"), .group(ContextMenuGroup(key: "group:mine", title: "Mine"), [ownEntry, .action("b")]),
                                  .separator, .action("c"), .action("d")])
    }

    /// A layout written by hand names only the rows it is about; the app's other rows go around them.
    @Test func anOwnRowStaysUnderTheRowItWasPutUnder() {
        #expect(drawn(ContextMenuLayout(items: [.item("a"), .item(own)]))
            == [.action("a"), ownEntry, .action("b"), .separator, .action("c"), .action("d")])
        #expect(drawn(ContextMenuLayout(items: [.item("c"), .item(own)]))
            == [.action("a"), .action("b"), .separator, .action("c"), ownEntry, .action("d")])
        // Two own rows under one row keep their order, and a row the app adds later goes after them.
        let two = ContextMenuLayout(items: [.item("a"), .item(own), .item("cmuxConfig.other"), .separator, .item("c"), .item("d")])
        #expect(two.normalized(against: generated).items
            == [.item("a"), .item(own), .item("cmuxConfig.other"), .item("b"), .separator, .item("c"), .item("d")])
    }

    @Test func anOwnActionIsInNoMenuByItself() {
        let every: (String) -> Bool = { _ in true }
        #expect(ContextMenuLayout(items: []).applied(to: generated, own: every) == generated)
        #expect(ContextMenuLayout.generated(generated).applied(to: generated, own: every) == generated)
        for menu in ActionMenuContext.allCases {
            #expect(!ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: menu)).contains { ContextMenuLayout.isOwn($0.rawValue) })
        }
    }

    /// Settings apply before cmux.json `actions` register, and a person can remove an action: the row
    /// is not drawn, the rest of the arrangement stays, and the row is back when the action is.
    @Test func aRowWhoseActionIsGoneKeepsItsPlace() {
        let layout = ContextMenuLayout(items: [.item("b"), .item(own), .item("a"), .separator, .item("c"), .item("d")], hidden: ["d"])
        #expect(drawn(layout, exists: false) == [.action("b"), .action("a"), .separator, .action("c")])
        #expect(layout.normalized(against: generated) == layout)
        #expect(drawn(layout) == [.action("b"), ownEntry, .action("a"), .separator, .action("c")])
        // A section or a submenu that held only that row leaves with it, with no divider doubled.
        let alone = ContextMenuLayout(items: [.item("a"), .item("b"), .separator, .item(own), .separator,
                                              .folder(key: "group:mine", title: "Mine", items: [.item(own + "2")]), .item("c"), .item("d")])
        #expect(drawn(alone, exists: false) == generated)
    }

    @Test func aHiddenOwnRowKeepsItsPlaceAndIsNotDrawn() {
        let layout = ContextMenuLayout(items: [.item("a"), .item(own), .item("b"), .separator, .item("c"), .item("d")], hidden: [own])
        #expect(layout.normalized(against: generated) == layout)
        #expect(drawn(layout) == generated)
        // Hidden with no place in the menu, it names nothing to hide.
        #expect(ContextMenuLayout(items: [], hidden: [own]).normalized(against: generated) == .generated(generated))
    }

    @Test func anOwnRowNamedTwiceShowsOnce() {
        let layout = ContextMenuLayout(items: [.item(own), .item("a"), .item(own), .item("b"), .separator, .item("c"), .item("d")])
        #expect(drawn(layout) == [ownEntry] + generated)
    }

    /// Only the person's own prefix is kept: an action the app retired, and one a repository brings
    /// (`cmuxProject.<name>`, palette only), are dropped from a layout as before.
    @Test func anyOtherUnknownRowIsDropped() {
        let layout = ContextMenuLayout(items: [.item("retired.action"), .item("cmuxProject.build")] + ContextMenuLayout.generated(generated).items)
        #expect(layout.normalized(against: generated) == .generated(generated))
        #expect(layout.applied(to: generated, own: { _ in true }) == generated)
    }

    @Test func theLayoutListsItsOwnRows() {
        let layout = ContextMenuLayout(items: [.item("a"), .item(own), .folder(key: "group:mine", title: "Mine", items: [.item("cmuxConfig.other")])],
                                       hidden: [own])
        #expect(layout.ownKeys == [own, "cmuxConfig.other"])
        #expect(!layout.isGenerated(for: generated))
    }

    /// The New Tab button's menu, as the app generates it, with an own row put under New Agent Chat.
    @Test func theNewTabMenuTakesAnOwnRowUnderNewAgentChat() throws {
        let menu = ContextMenuCatalog.shared.entries(for: .newTab)
        let chat = try #require(menu.firstIndex(of: .action("palette.newAgentChat")))
        let layout = ContextMenuLayout(items: [.item("palette.newAgentChat"), .item(own)])
        var expected = menu
        expected.insert(ownEntry, at: chat + 1)
        let drawn = layout.applied(to: menu) { [own] in $0 == own }
        #expect(drawn == expected)
        #expect(layout.applied(to: menu) == menu, "an action that does not exist leaves the menu as the app makes it")
    }
}
