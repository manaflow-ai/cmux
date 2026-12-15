@testable import CmuxTabsKit
import Testing

/// The grid's More menu shows the host's own sections (a workspace's actions) under the rows about
/// every tab (Aziz, 2026-12-15: "the top-right ellipsis menu should have workspace-level actions
/// ... in addition to the all-tabs options").
@MainActor
struct OverviewMenuTests {
    private func row(_ title: String, destructive: Bool = false) -> TabsKitMenuItem {
        TabsKitMenuItem(title: title, systemImage: "circle", isDestructive: destructive) {}
    }

    private func titles(_ sections: [TabsKitMenuSection]) -> [[String]] { sections.map { $0.items.map(\.title) } }

    /// A section the host left empty draws no divider and no header, here and inside a submenu.
    @Test func emptySectionsAreLeftOut() {
        let move = TabsKitMenuItem(title: "Move", systemImage: "folder", children: [[], [row("Group A")], []])
        let shown = OverviewMenu.sections([
            TabsKitMenuSection([]), TabsKitMenuSection(title: "cmux", [row("Rename"), move]), TabsKitMenuSection(title: "Empty", []),
            TabsKitMenuSection([row("Close", destructive: true)]),
        ])
        #expect(titles(shown) == [["Rename", "Move"], ["Close"]])
        #expect(shown[0].items[1].children.map { $0.map(\.title) } == [["Group A"]])
    }

    /// The host's order, roles and enablement reach the menu as given, with each section's header
    /// and each row's spoken words.
    @Test func rowsKeepTheirOrderRolesHeadersAndSpokenWords() {
        var off = row("Pin")
        off.isEnabled = false
        off.accessibilityLabel = "Pin Workspace"
        let shown = OverviewMenu.sections([TabsKitMenuSection(title: "cmux", [row("Rename"), off]), TabsKitMenuSection([row("Close", destructive: true)])])
        let rows = shown.flatMap(\.items)
        #expect(shown.map(\.title) == ["cmux", nil])
        #expect(rows.map(\.title) == ["Rename", "Pin", "Close"])
        #expect(rows.map(\.isDestructive) == [false, false, true])
        #expect(rows.map(\.isEnabled) == [true, false, true])
        #expect(rows.map(\.accessibilityLabel) == [nil, "Pin Workspace", nil])
    }

    /// A host with nothing to add adds nothing: the menu is the kit's own row about every tab.
    @Test func noSectionsFromAHostWithNone() {
        #expect(OverviewMenu.sections([]).isEmpty)
        #expect(OverviewMenu.sections([TabsKitMenuSection([]), TabsKitMenuSection(title: "cmux", [])]).isEmpty)
        #expect(OverviewMenu.closeAllTitle == "Close All Tabs")
    }
}
