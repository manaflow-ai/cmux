import CmuxDomain
import CmuxTabsKit
import SwiftUI
import UIKit

/// The page menu (the toolbar's menu glyph) and a card's long-press menu. Each row is one of the
/// Mac's own tab actions, under the Mac's title. A row whose action is not behind a port yet is
/// left out, never shown disabled.
extension WorkspaceTabsSource {
    /// The card's long-press menu: the Mac's top tab rows and its group rows. The tabs library
    /// adds Close Tab and Close Other Tabs itself.
    func cardMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        guard let tab = port.tab(kit.id) else { return [] }
        return [editItems(tab), groupItems(tab)].filter { !$0.isEmpty }
    }

    func pageMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        guard let tab = port.tab(kit.id) else { return [] }
        let id = tab.id
        let own = provider.actions(for: tab, in: workspace).map { action in
            TabsKitMenuItem(
                id: action.id, title: action.title, systemImage: action.symbol, isEnabled: action.isEnabled,
                isDestructive: action.isDestructive, action: action.perform
            )
        }
        let edit = editItems(tab) + groupItems(tab)
        let close = TabsKitMenuItem(title: "Close Tab", systemImage: "xmark", isDestructive: true) { [weak self] in
            Task { _ = await self?.close(id) }
        }
        let leave = TabsKitMenuItem(title: "All Workspaces", systemImage: "square.stack.3d.up") { [weak self] in
            self?.exit()
        }
        let groups: [[TabsKitMenuItem]] = switch tab.kind {
        case .agentChat:
            [own, edit, [leave], [close]]
        case .terminal:
            // No "All Workspaces": Back leaves the workspace.
            [own, copyDirectoryItems(tab), edit, [close]]
        case .browser:
            [own, linkItems(tab), edit, [leave], [close]]
        }
        return groups.filter { !$0.isEmpty }
    }

    /// The Mac's tab menu, top rows: Rename Tab…, Pin Tab or Unpin Tab, Duplicate Tab.
    private func editItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard port.capabilities.canEdit else { return [] }
        let id = tab.id
        let pinned = tab.isPinned
        return [
            TabsKitMenuItem(title: "Rename Tab…", systemImage: "pencil") { [weak self] in self?.renamingTab = tab },
            TabsKitMenuItem(title: pinned ? "Unpin Tab" : "Pin Tab", systemImage: pinned ? "pin.slash" : "pin") { [weak self] in
                Task { await self?.setPinned(!pinned, for: id) }
            },
            TabsKitMenuItem(title: "Duplicate Tab", systemImage: "plus.square.on.square") { [weak self] in
                Task { await self?.duplicate(id) }
            },
        ]
    }

    /// The Mac's group section (New Tab Group, Add Tab to Group…, Remove Tab from Group), then the
    /// tab's group itself, whose actions the Mac puts on the group's chip.
    private func groupItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard port.capabilities.canEdit else { return [] }
        let id = tab.id
        if let group = tab.group {
            return [
                TabsKitMenuItem(title: WorkspaceTabGroupEdit.remove(tab: id).title, systemImage: "rectangle.badge.minus") { [weak self] in
                    Task { await self?.editGroup(.remove(tab: id)) }
                },
                TabsKitMenuItem(id: "tab-group-actions", title: "Tab Group: \(group.displayName)…", systemImage: "folder") { [weak self] in
                    self?.groupRoute = group.id
                },
            ]
        }
        // A pinned tab is never in a group.
        guard !tab.isPinned else { return [] }
        var items = [
            TabsKitMenuItem(title: WorkspaceTabGroupEdit.create(tab: id).title, systemImage: "rectangle.badge.plus") { [weak self] in
                Task { await self?.editGroup(.create(tab: id)) }
            },
        ]
        if !port.groups.isEmpty {
            items.append(TabsKitMenuItem(title: WorkspaceTabGroupEdit.add(tab: id, to: "").title, systemImage: "rectangle.stack.badge.plus") { [weak self] in
                self?.addingToGroupTab = tab
            })
        }
        return items
    }

    private func copyDirectoryItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard let directory = tab.subtitle, !directory.isEmpty else { return [] }
        return [TabsKitMenuItem(title: "Copy Directory", systemImage: "doc.on.doc") { UIPasteboard.general.string = directory }]
    }

    /// Copy Link, Reload (when the page is live) and Open in Safari: the page's web address on
    /// this iPhone.
    private func linkItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        let id = tab.id
        let browsing = provider.browsing(for: tab)
        let url = browsing?.url ?? tab.url
        let web = url.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        var items = [
            TabsKitMenuItem(title: "Copy Link", systemImage: "link", isEnabled: url != nil) { UIPasteboard.general.url = url },
        ]
        if browsing != nil {
            items.append(TabsKitMenuItem(title: "Reload", systemImage: "arrow.clockwise") { [weak self] in
                self?.browse(.reloadOrStop, id)
            })
        }
        items.append(TabsKitMenuItem(title: "Open in Safari", systemImage: "safari", isEnabled: web != nil) {
            if let web { UIApplication.shared.open(web) }
        })
        return items
    }
}
