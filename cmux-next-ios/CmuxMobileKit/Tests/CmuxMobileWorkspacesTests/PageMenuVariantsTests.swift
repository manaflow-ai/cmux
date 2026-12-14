#if os(iOS)
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces

/// The page menu's prototypes (developer switch `devswitch.tabs.pageMenu`; Aziz, 2026-12-06: "since
/// we have a top drawer menu this native menu has most of its actions duplicated"). For each variant
/// and tab kind it measures the menu the ≡ opens beside the drawer: its rows at the top level, the
/// rows it repeats from the drawer (and how many of those are the tab's own management rows), the
/// taps to seven common actions, and that every action of the tab is still reachable on the phone.
/// Each measurement is one `PAGEMENU_METRIC {json}` line of the attachment `pagemenu-metrics.txt`
/// (also printed) for the report.
@MainActor @Suite(.serialized) struct PageMenuVariantsTests {
    /// The terminal's own rows as the Ghostty content lists them (`GhosttyTerminalTabContent.actions`).
    @MainActor final class GhosttyLikeTerminal: TerminalTabContent {
        func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
        func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
        func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TerminalTabAction] {
            [("Files and Links", "folder"), ("Paste", "doc.on.clipboard"), ("Find…", "magnifyingglass"), ("Clear", "clear"),
             ("Select Text…", "character.cursor.ibeam"), ("Select All", "selection.pin.in.out"), ("Send Text…", "text.cursor"),
             ("Scroll to Top", "arrow.up.to.line"), ("Scroll to Bottom", "arrow.down.to.line")]
                .map { TerminalTabAction(title: $0.0, systemImage: $0.1) {} }
        }
    }

    /// The mock `ws-cmux` (an agent chat, a terminal and a web page) with a simulator tab added.
    func make() -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        if let index = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) {
            store.workspaces[index].tabs.append(WorkspaceTab(id: "t-sim", kind: .simulator, title: "iPhone 17 Pro"))
        }
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        return (store, WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: GhosttyLikeTerminal(), creator: creator))
    }

    static let kinds: [(kind: String, id: String)] = [("browser", "t-docs"), ("terminal", "t-zsh"), ("agent", "t-claude"), ("simulator", "t-sim")]

    /// The seven actions, by row id (a web page's Reload is its row's own button too).
    static let actions: [(name: String, id: String)] = [
        ("Reload", "Reload"), ("Copy Link", "Copy Link"), ("Open in Safari", "Open in Safari"), ("Rename Tab", "Rename Tab…"),
        ("Close Tab", "Close Tab"), ("Move Tab", "Move Tab to Workspace…"), ("Copy Tab ID", "Copy Tab ID"),
    ]

    struct Metric: Encodable {
        var variant: String
        var kind: String
        /// Rows the ≡ shows at once (D: the drawer's, which it opens).
        var topLevel: Int
        /// Of those, rows the drawer lists too (D: none, there is no second list).
        var alsoInDrawer: Int
        /// Of those, the tab's own management rows (rename, pin, move, groups, copy ids, close…).
        var tabRowsRepeated: Int
        /// Taps from the page to each action through the ≡ ("drawer 2": not in the ≡, the chip's drawer).
        var taps: [String: String]
        /// Every row of the tab's menus is reachable on the phone (≡, drawer, long-press, palette).
        var allReachable: Bool
        var rows: [String]
    }

    /// The rows the drawer lists for the tab's own management: what a person does to the tab rather
    /// than to the page on it.
    func tabRowIDs(_ source: WorkspaceTabsSource, _ tab: WorkspaceTab) throws -> Set<String> {
        let workspace = try #require(source.workspace)
        let rows = source.editItems(tab) + source.newTabItems(tab) + source.groupItems(tab) + source.moveItems(tab)
            + source.savedGroupItems(tab) + source.paletteItems + source.messageItems(tab, in: workspace)
            + source.copyItems(tab, in: workspace) + source.chatsItems + source.sideCloseItems(tab)
        return Set(rows.map(\.id)).union(["All Workspaces", "workspace.reveal", "Close Tab", "panes", "screens"])
    }

    func measure(_ variant: PageMenuVariant, _ kind: String, _ id: String, _ source: WorkspaceTabsSource) throws -> Metric {
        let kit = try #require(source.tabs.first { $0.id == id })
        let tab = try #require(source.workspaceTab(id))
        // The palette lists the tab on screen's actions: this one.
        source.activate(id)
        let drawer = TabsKitMenuItem.flattened(source.pageMenu(for: kit, from: .tabDrawer)).flatMap { $0 }
        let drawerIDs = Set(drawer.map(\.id))
        let opensDrawer = variant == .drawer
        let menu = opensDrawer ? [] : source.pageMenu(for: kit, variant: variant).flatMap { $0 }
        let top = opensDrawer ? drawer : menu
        let nested = Set(menu.flatMap { $0.children.flatMap { $0 } }.map(\.id))
        let palette = Set(source.paletteActions().map { $0.id.replacingOccurrences(of: "menu.", with: "") })
        let card = Set(source.cardMenu(for: kit).flatMap { $0 }.map(\.id))
        let repeated = opensDrawer ? [] : menu.filter { drawerIDs.contains($0.id) }
        let tabRows = try tabRowIDs(source, tab)
        var taps: [String: String] = [:]
        for action in Self.actions {
            let shown = Set(top.map(\.id))
            if action.id == "Reload", tab.kind == .browser {
                taps[action.name] = "1 (row ⟳)"
            } else if !drawerIDs.contains(action.id), !shown.contains(action.id) {
                taps[action.name] = "—"
            } else if shown.contains(action.id) {
                let index = (top.firstIndex { $0.id == action.id } ?? 0) + 1
                taps[action.name] = "2 (row \(index)/\(top.count))"
            } else if nested.contains(action.id) {
                taps[action.name] = "3 (More)"
            } else if variant == .palette, palette.contains(action.id) {
                taps[action.name] = "3 (All Actions…, search)"
            } else {
                taps[action.name] = "drawer 2"
            }
        }
        // Reachable: the ≡ (its submenus too), the drawer, a card's long-press menu, the palette.
        let everything = drawerIDs.union(card)
        let reachable = Set(top.map(\.id)).union(nested).union(drawerIDs).union(card).union(palette)
            .union([WorkspaceTabsSource.paletteItemID])
        return Metric(variant: variant.rawValue, kind: kind, topLevel: top.count, alsoInDrawer: repeated.count,
                      tabRowsRepeated: repeated.filter { tabRows.contains($0.id) }.count, taps: taps,
                      allReachable: everything.isSubset(of: reachable),
                      rows: top.map { $0.children.isEmpty ? $0.title : "\($0.title) ›" })
    }

    /// The lines, printed and kept as a test attachment (the run's evidence keeps attachments, not
    /// the test's output).
    func record(_ lines: [String], _ name: String) {
        let text = lines.joined(separator: "\n")
        print(text)
        Testing.Attachment.record(text, named: name)
    }

    /// Every variant on every kind: measured, recorded, and held to its promise.
    @Test func everyVariantOnEveryKind() throws {
        let (_, source) = make()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        defer { record(lines, "pagemenu-metrics.txt") }
        for variant in PageMenuVariant.allCases {
            for (kind, id) in Self.kinds {
                let m = try measure(variant, kind, id, source)
                let json = try encoder.encode(m)
                lines.append("PAGEMENU_METRIC \(String(decoding: json, as: UTF8.self))")
                #expect(m.allReachable, "\(variant) \(kind): a row of the tab is reachable nowhere")
                switch variant {
                case .full:
                    // Today: the ≡ repeats the drawer row for row.
                    #expect(m.alsoInDrawer == m.topLevel, "\(kind): \(m.rows)")
                case .drawer:
                    #expect(m.alsoInDrawer == 0)
                case .page, .submenu, .palette:
                    // Concise, and none of the tab's own rows but Close Tab repeated.
                    #expect(m.topLevel <= 9, "\(variant) \(kind): \(m.rows)")
                    #expect(m.tabRowsRepeated <= 1, "\(variant) \(kind): \(m.rows)")
                }
            }
        }
    }

    /// Today's ≡ row by row: where else the phone offers it (the drawer, a card's long-press menu,
    /// the palette, the web page's own ⟳). One `PAGEMENU_DUP {json}` line per kind, in the attachment
    /// `pagemenu-dup.txt`, for the report.
    @Test func todaysRowsAndWhereElseTheyAre() throws {
        struct Row: Encodable { var title: String; var drawer: Bool; var longPress: Bool; var palette: Bool; var onScreen: Bool }
        struct Table: Encodable { var kind: String; var rows: [Row] }
        let (_, source) = make()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        defer { record(lines, "pagemenu-dup.txt") }
        for (kind, id) in Self.kinds {
            let kit = try #require(source.tabs.first { $0.id == id })
            source.activate(id)
            let drawer = Set(TabsKitMenuItem.flattened(source.pageMenu(for: kit, from: .tabDrawer)).flatMap { $0 }.map(\.id))
            // TabsKit adds Close Tab and Close Other Tabs to a card's menu itself.
            let card = Set(source.cardMenu(for: kit).flatMap { $0 }.map(\.id)).union(["Close Tab"])
            let palette = Set(source.paletteActions().map { $0.id.replacingOccurrences(of: "menu.", with: "") })
            // Today's ≡ beside the drawer: the drawer's rows (a web page's: its short system menu,
            // whose More holds the drawer's other rows; WebPageMenuTests).
            let menu = kind == "browser" ? TabsKitMenuItem.flattened(source.pageMenu(for: kit, from: .pageMenu(besideDrawer: true)))
                .map { $0.filter { $0.id != WorkspaceTabsSource.shareItemID } }
                : source.pageMenu(for: kit, from: .pageMenu(besideDrawer: true))
            let rows = menu.flatMap { $0 }.map { item in
                Row(title: item.title, drawer: drawer.contains(item.id), longPress: card.contains(item.id),
                    palette: palette.contains(item.id) || item.id == WorkspaceTabsSource.paletteItemID,
                    onScreen: kind == "browser" && item.id == "Reload")
            }
            #expect(rows.allSatisfy { $0.drawer }, "\(kind): today's ≡ lists a row the drawer does not")
            let json = try encoder.encode(Table(kind: kind, rows: rows))
            lines.append("PAGEMENU_DUP \(String(decoding: json, as: UTF8.self))")
        }
    }

    /// B keeps every row of the tab in the ≡ itself (More holds the rest); C reaches every row through
    /// its All Actions… (the palette); A leaves the tab's rows to the drawer.
    @Test func eachVariantReachesTheRestItsOwnWay() throws {
        let (_, source) = make()
        for (kind, id) in Self.kinds {
            let kit = try #require(source.tabs.first { $0.id == id })
            source.activate(id)
            let full = Set(source.pageMenu(for: kit).flatMap { $0 }.map(\.id))
            let b = source.pageMenu(for: kit, variant: .submenu).flatMap { $0 }
            let inB = Set(b.map(\.id)).union(b.flatMap { $0.children.flatMap { $0 } }.map(\.id))
            #expect(full.isSubset(of: inB), "\(kind): B leaves out \(full.subtracting(inB))")
            let c = source.pageMenu(for: kit, variant: .palette).flatMap { $0 }
            #expect(c.contains { $0.id == WorkspaceTabsSource.allActionsItemID }, "\(kind): C has All Actions…")
            let palette = Set(source.paletteActions().map { $0.id.replacingOccurrences(of: "menu.", with: "") })
            let inC = Set(c.map(\.id)).union(palette).union([WorkspaceTabsSource.paletteItemID])
            #expect(full.isSubset(of: inC), "\(kind): C reaches nowhere \(full.subtracting(inC))")
            let a = source.pageMenu(for: kit, variant: .page).flatMap { $0 }
            #expect(!a.contains { $0.id == "Rename Tab…" || $0.id == "Copy Tab ID" }, "\(kind): A repeats tab rows")
            #expect(Set(a.map(\.id)).subtracting([WorkspaceTabsSource.shareItemID]).isSubset(of: full))
        }
        // B's More on a web page: the tab's own rows, one level down.
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        let more = try #require(source.pageMenu(for: docs, variant: .submenu).flatMap { $0 }.first { $0.id == WorkspaceTabsSource.moreItemID })
        let inside = more.children.flatMap { $0 }.map(\.title)
        for title in ["Rename Tab…", "Move Tab to Workspace…", "Copy Tab ID"] { #expect(inside.contains(title), "\(title) in \(inside)") }
    }

    /// Every variant keeps the tab menus' trim (MenuTrimTests): no Panes or Screens row at any level,
    /// on a workspace whose Mac lists two panes and two screens, and the Chief row, wherever a variant
    /// lists it (today's, B's More, the chip's menu D opens, C's palette), reads Mention in Chief….
    @Test func everyVariantKeepsTheMenuTrim() throws {
        let (store, source) = make()
        let ids = try #require(store.workspace(id: "ws-cmux")?.tabs.map(\.id))
        let last = try #require(ids.last)
        store.updateWorkspace("ws-cmux") {
            $0.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
                WorkspaceLayout.Pane(id: 1, tabIDs: Array(ids.dropLast()), activeTabID: ids[0], isFocused: true),
                WorkspaceLayout.Pane(id: 2, tabIDs: [last], activeTabID: last),
            ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
            $0.screens = [MacScreen(id: 1, isActive: true, activePane: 1, panes: [1], tabIDs: Array(ids.dropLast())),
                          MacScreen(id: 2, name: "logs", activePane: 2, panes: [2], tabIDs: [last])]
        }
        #expect(source.layout?.panes.count == 2 && source.workspace?.screens.count == 2)
        // A signed-in shell's Chief, so the tab menus list their Chief row.
        let compose = ChiefMessenger.shared.compose
        ChiefMessenger.shared.compose = { _ in }
        defer { ChiefMessenger.shared.compose = compose }
        func trimmed(_ titles: [String]) -> Bool {
            !titles.contains { $0.hasPrefix("Panes") || $0.hasPrefix("Screens") || $0.hasPrefix("Send Message") }
        }
        for (kind, id) in Self.kinds where kind != "simulator" {
            let kit = try #require(source.tabs.first { $0.id == id })
            source.activate(id)
            for variant in PageMenuVariant.allCases {
                // D's ≡ opens the chip's menu: the drawer surface's rows.
                let menu = variant == .drawer ? source.pageMenu(for: kit, from: .tabDrawer) : source.pageMenu(for: kit, variant: variant)
                let rows = menu.flatMap { $0 }
                let all = rows + rows.flatMap { $0.children.flatMap { $0 } }
                #expect(!all.contains { ["panes", "screens"].contains($0.id) }, "\(variant) \(kind): \(all.map(\.title))")
                #expect(trimmed(all.map(\.title)), "\(variant) \(kind): \(all.map(\.title))")
                let chief = all.filter { $0.id == "tab.messageAbout" }
                #expect(chief.allSatisfy { $0.title == ChiefMessageAbout.menuTitle }, "\(variant) \(kind): \(chief.map(\.title))")
                if variant != .page, variant != .palette {
                    #expect(chief.count == 1, "\(variant) \(kind) lists Mention in Chief…: \(all.map(\.title))")
                }
            }
            // C's All Actions… and A's chip menu reach Chief through the palette and the drawer surface.
            let palette = source.paletteActions().map(\.title)
            #expect(palette.contains(ChiefMessageAbout.menuTitle) && trimmed(palette), "\(kind): \(palette)")
        }
    }

    /// A web page's prototypes offer Share… with its link; today's menu does not.
    @Test func shareIsOfferedForAWebAddress() throws {
        let (_, source) = make()
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        #expect(!source.pageMenu(for: docs).flatMap { $0 }.contains { $0.id == WorkspaceTabsSource.shareItemID })
        for variant in [PageMenuVariant.page, .submenu, .palette] {
            #expect(source.pageMenu(for: docs, variant: variant).flatMap { $0 }.contains { $0.id == WorkspaceTabsSource.shareItemID },
                    "\(variant) lists Share…")
        }
        let zsh = try #require(source.tabs.first { $0.id == "t-zsh" })
        #expect(!source.pageMenu(for: zsh, variant: .page).flatMap { $0 }.contains { $0.id == WorkspaceTabsSource.shareItemID })
    }

    /// The switch shapes only the page menu beside the drawer: the drawer itself lists its own rows
    /// and a page menu with no drawer beside it (horizontal tabs off) lists every row, whatever it
    /// says; "drawer" sends the ≡ to the drawer.
    @Test func theSwitchShapesOnlyThePageMenuBesideTheDrawer() throws {
        let (_, source) = make()
        let key = DevSwitch.tabsPageMenu.key
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        let full = source.pageMenu(for: docs).map { $0.map(\.id) }
        let drawer = source.drawerMenu(for: docs).map { $0.map(\.id) }
        #expect(PageMenuVariant.current() == .full)
        #expect(source.pageMenu(for: docs, from: .pageMenu(besideDrawer: true)).map { $0.map(\.id) }
                == source.webPageMenu(for: docs).map { $0.map(\.id) })
        #expect(source.webPageMenuIsSystemMenu)
        #expect(!source.pageMenuOpensTabDrawer(for: docs))
        UserDefaults.standard.set("page", forKey: key)
        #expect(PageMenuVariant.current() == .page)
        #expect(!source.webPageMenuIsSystemMenu)
        #expect(source.pageMenu(for: docs, from: .tabDrawer).map { $0.map(\.id) } == drawer)
        #expect(source.pageMenu(for: docs, from: .pageMenu(besideDrawer: false)).map { $0.map(\.id) } == full)
        #expect(source.pageMenu(for: docs, from: .pageMenu(besideDrawer: true)).map { $0.map(\.id) }
                == source.pageMenu(for: docs, variant: .page).map { $0.map(\.id) })
        UserDefaults.standard.set("drawer", forKey: key)
        #expect(source.pageMenuOpensTabDrawer(for: docs))
        UserDefaults.standard.set("nonsense", forKey: key)
        #expect(PageMenuVariant.current() == .full)
    }

    /// The drawer shows a submenu's rows inline (`TabsKitMenuItem.flattened`), in place.
    @Test func flattenedListsSubmenuRowsInPlace() {
        func row(_ id: String) -> TabsKitMenuItem { TabsKitMenuItem(id: id, title: id, systemImage: "circle") {} }
        let menu = [[row("a"), TabsKitMenuItem(id: "more", title: "More", systemImage: "ellipsis", children: [[row("b")], [row("c"), row("d")]]), row("e")], [row("f")]]
        #expect(TabsKitMenuItem.flattened(menu).map { $0.map(\.id) } == [["a"], ["b"], ["c", "d"], ["e"], ["f"]])
        #expect(TabsKitMenuItem.flattened([[row("x")]]).map { $0.map(\.id) } == [["x"]])
    }
}
#endif
