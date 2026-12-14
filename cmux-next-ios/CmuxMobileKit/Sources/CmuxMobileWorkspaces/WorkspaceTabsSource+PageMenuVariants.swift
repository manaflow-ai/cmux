#if os(iOS)
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import UIKit

/// What a tab's page menu lists while the tab's drawer is one tap away (developer switch
/// `devswitch.tabs.pageMenu`). With horizontal tabs the drawer out of the active chip is the tab's
/// whole menu, and a web page's ≡ (its bottom row) opened a page menu with the very same rows (Aziz,
/// 2026-12-06: "since we have a top drawer menu this native menu has most of its actions
/// duplicated"). Each prototype keeps every row reachable: the drawer, a card's long-press menu and
/// the command palette are unchanged, and a page menu opened with no drawer beside it (horizontal
/// tabs off) stays whole. The drawer itself lists about half of the tab's rows (`drawerMenu(for:)`).
public enum PageMenuVariant: String, CaseIterable, Sendable {
    /// Today's menu: the drawer's rows.
    case full
    /// A: the page's own tools (find, copy, share, open elsewhere), then Close Tab. What a tab is
    /// (its name, place, group, links) stays in the drawer.
    case page
    /// B: the same tools, then More, a submenu with every other row of the tab, then Close Tab.
    case submenu
    /// C: the first four tools, All Actions… (the command palette, searchable), Close Tab.
    case palette
    /// D: no page menu of its own: the ≡ opens the tab's drawer.
    case drawer

    /// The switch's value (`full` when unset or unknown). Builds without the Developer page remove
    /// every stored switch at launch, so they always use `full`.
    public static func current(_ defaults: UserDefaults = .standard) -> PageMenuVariant {
        PageMenuVariant(rawValue: DevSwitch.tabsPageMenu.current(in: defaults)) ?? .full
    }
}

extension WorkspaceTabsSource {
    static let shareItemID = "browser.share"
    static let moreItemID = "pageMenu.more"
    static let allActionsItemID = "pageMenu.allActions"
    static let closeTabItemID = "Close Tab"
    static let stopAgentItemID = "Stop Agent"

    /// The page's own tools, in the page menu's order, by row id: what a person does to the page on
    /// screen rather than to the tab. A web page's Reload is its row's own button beside the ≡;
    /// terminal and chat rows not listed (Clear, Scroll to Top, Jump to Turn…) stay in More, the
    /// drawer and the palette.
    static func pageToolIDs(_ kind: WorkspaceTab.Kind) -> [String] {
        switch kind {
        case .browser:
            ["browser.find", "Copy Link", shareItemID, "Open in Safari", "browser.openOnPhone", "browser.mirrorFromMac", "Hard Reload"]
        case .terminal:
            ["tab.toggleTerminalChat", restartShellTitle, "Paste", "Find…", "Select Text…", "Files and Links", "Copy Directory"]
        case .agent:
            ["tab.toggleTerminalChat", "Find in Chat…", "Agent Edits", "Files and Artifacts", "chat.sessionInfo", "chat.copy"]
        case .simulator:
            ["Home", "Lock"]
        }
    }

    /// The tab's menu where it opens: the drawer lists its own rows (`drawerMenu(for:)`); beside
    /// the drawer the page menu is the switch's prototype (today's: the drawer's rows); a page menu
    /// with no drawer beside it lists every row.
    public func pageMenu(for kit: TabsKitTab, from surface: TabsKitMenuSurface) -> [[TabsKitMenuItem]] {
        switch surface {
        case .tabDrawer: drawerMenu(for: kit)
        case .pageMenu(besideDrawer: true):
            // A web page's ≡ (its bottom row's, a system menu) is the short web page menu unless
            // the switch picks a prototype.
            PageMenuVariant.current() == .full && workspaceTab(kit.id)?.kind == .browser
                ? webPageMenu(for: kit) : pageMenu(for: kit, variant: .current())
        case .pageMenu(besideDrawer: false): pageMenu(for: kit)
        }
    }

    /// A web page's ≡ beside the drawer is a system menu of `webPageMenu(for:)` (no prototype picked).
    public var webPageMenuIsSystemMenu: Bool { PageMenuVariant.current() == .full }

    /// A web page's ≡ beside the drawer: a short system menu (Aziz, 2026-12-13: the ≡ menu "looks
    /// deformed": about 14 rows, wrapping two-line titles, a disabled Open in Safari, over the bottom
    /// row). At the top, the page's own tools (Find…, Copy Link, Share…, Open in Safari) and Open on
    /// iPhone or Mirror from Mac; More holds the drawer's other rows (Hard Reload, the tab's name,
    /// pin, copy, group and move, Mention in Chief…, Command Palette…, which finds every other row);
    /// Close Tab last. Reload is the row's own ⟳. A row that could not run now is left out rather
    /// than shown dimmed, and every title fits one line (the Mac's name is not in Mirror's).
    func webPageMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        guard let tab = workspaceTab(kit.id), tab.kind == .browser else { return drawerMenu(for: kit) }
        let drawer = drawerMenu(for: kit).map { $0.filter(\.isEnabled) }
        var rows: [String: TabsKitMenuItem] = [:]
        for item in drawer.flatMap({ $0 }) { rows[item.id] = item }
        if let share = shareItem(tab) { rows[share.id] = share }
        let tools = Self.webToolIDs.compactMap { rows[$0] }
        let placement = Self.webPlacementIDs.compactMap { id in
            rows[id].map { item in
                var item = item
                if id == "browser.mirrorFromMac" { item.title = String(localized: "tabs.pageMenu.mirrorFromMac", defaultValue: "Mirror from Mac") }
                return item
            }
        }
        let close = rows[Self.closeTabItemID].map { [$0] } ?? []
        let shown = Set((tools + placement + close).map(\.id)).union([Self.reloadTitle])
        let rest = drawer.map { $0.filter { !shown.contains($0.id) } }.filter { !$0.isEmpty }
        let more = rest.isEmpty ? [] : [TabsKitMenuItem(id: Self.moreItemID, title: String(localized: "tabs.pageMenu.more", defaultValue: "More"),
                                                        systemImage: "ellipsis.circle", children: rest)]
        return [tools, placement, more, close].filter { !$0.isEmpty }
    }

    /// A web page's own tools at the top of its ≡, in order.
    static let webToolIDs = ["browser.find", "Copy Link", shareItemID, "Open in Safari"]
    /// Where the page shows: here (Open on iPhone) or the Mac's, mirrored (Mirror from Mac).
    static let webPlacementIDs = ["browser.openOnPhone", "browser.mirrorFromMac"]

    /// D: the ≡ opens the tab's drawer (a tab the Mac listed; the screen sharing tab keeps its menu).
    public func pageMenuOpensTabDrawer(for kit: TabsKitTab) -> Bool {
        PageMenuVariant.current() == .drawer && workspaceTab(kit.id) != nil
    }

    /// The page menu as `variant` builds it for `kit`: today's and D's are the drawer's rows; the
    /// prototypes are made of every row of the tab.
    func pageMenu(for kit: TabsKitTab, variant: PageMenuVariant) -> [[TabsKitMenuItem]] {
        guard variant != .full, variant != .drawer, let tab = workspaceTab(kit.id) else { return drawerMenu(for: kit) }
        let full = pageMenu(for: kit)
        var rows: [String: TabsKitMenuItem] = [:]
        for item in full.flatMap({ $0 }) where rows[item.id] == nil { rows[item.id] = item }
        if let share = shareItem(tab) { rows[share.id] = share }
        let tools = Self.pageToolIDs(tab.kind).compactMap { rows[$0] }
        let ends = [Self.stopAgentItemID, Self.closeTabItemID].compactMap { rows[$0] }
        switch variant {
        case .full, .drawer:
            return drawerMenu(for: kit)
        case .page:
            return [tools, ends].filter { !$0.isEmpty }
        case .submenu:
            let shown = Set((tools + ends).map(\.id))
            let rest = full.map { $0.filter { !shown.contains($0.id) } }.filter { !$0.isEmpty }
            let more = TabsKitMenuItem(id: Self.moreItemID, title: String(localized: "tabs.pageMenu.more", defaultValue: "More"),
                                       systemImage: "ellipsis.circle", children: rest)
            return [tools, rest.isEmpty ? [] : [more], ends].filter { !$0.isEmpty }
        case .palette:
            let all = TabsKitMenuItem(id: Self.allActionsItemID,
                                      title: String(localized: "tabs.pageMenu.allActions", defaultValue: "All Actions…"),
                                      systemImage: "magnifyingglass") { [weak self] in self?.openPalette() }
            return [Array(tools.prefix(4)), [all], ends].filter { !$0.isEmpty }
        }
    }

    /// Share… for a web page with a web address: the system share sheet with its link (Safari's page
    /// menu leads with it). Only the prototypes list it.
    func shareItem(_ tab: WorkspaceTab) -> TabsKitMenuItem? {
        guard tab.kind == .browser,
              let url = browser(tab).url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return TabsKitMenuItem(id: Self.shareItemID, title: String(localized: "tabs.pageMenu.share", defaultValue: "Share…"),
                               systemImage: "square.and.arrow.up") {
            PageShareSheet.present(url)
        }
    }
}

/// The system share sheet for a page's link, from the key window's top controller.
@MainActor
enum PageShareSheet {
    static func present(_ url: URL) {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        top.present(sheet, animated: true)
    }
}
#endif
