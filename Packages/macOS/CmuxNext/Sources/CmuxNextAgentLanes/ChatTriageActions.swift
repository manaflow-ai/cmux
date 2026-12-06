public import AppKit
public import CmuxNextActions
public import CmuxNextDesign
public import CmuxNextPalette
public import CmuxNextSidebar
import Foundation

/// Shared entrypoints for chat Snooze, Wake, Settle (Mark Done), Reopen, and Never Auto-Settle
/// across hover buttons, context menus, focused-row keyboard shortcuts, and the Command Palette.
@MainActor
public struct ChatTriageActions {
    public init() {}
    public static let paletteProviderID = "sidebar.priority.chatTriage"

    /// Maps a Priority row action to its registered ActionID and chat id, or nil for local/triage actions.
    public static func route(
        _ action: SidebarPriorityAction,
        markRead: ActionID,
        togglePin: ActionID,
        snooze: ActionID,
        archive: ActionID,
        restore: ActionID
    ) -> (ActionID, String)? {
        switch action {
        case .markRead(let id): (markRead, id)
        case .togglePin(let id): (togglePin, id)
        case .snooze(let id): (snooze, id)
        case .archive(let id): (archive, id)
        case .restore(let id): (restore, id)
        case .open, .setCollapsed, .toggleShown, .place, .answer, .setFilter, .markAllRead, .openArchived, .setArchivedFolded,
             .showMoreArchived, .snoozeChoice, .snoozeCustom, .wake, .settle, .reopen, .toggleNeverSettle,
             .openSnoozed, .setSnoozedFolded, .openDone, .setDoneFolded, .showMoreDone: nil
        }
    }

    /// Shared triage mutation path for snooze presets, custom snooze sheet, wake, settle, reopen,
    /// and per-chat Never Auto-Settle.
    public static func performTriage(
        _ action: SidebarPriorityAction,
        chats: AgentPriorityChats = .app,
        window: NSWindow? = nil,
        toasts: CmuxToastCenter = .shared
    ) {
        let targetWindow = window ?? NSApp?.keyWindow
        switch action {
        case .snoozeChoice(let id, let choice):
            if toasts.v2 {
                _ = chats.snooze(id, choice: choice, undo: toasts, in: targetWindow, message: ChatTriageStrings.snoozedChat)
            } else {
                _ = chats.snooze(id, choice: choice)
            }
        case .snoozeCustom(let id):
            let title = chats.entry(id)?.title ?? chats.lane(id)?.title ?? id
            CustomSnoozeSheet(chatTitle: title) { date in
                if toasts.v2 {
                    _ = chats.snooze(id, choice: .custom(date), undo: toasts, in: targetWindow, message: ChatTriageStrings.snoozedChat)
                } else {
                    _ = chats.snooze(id, choice: .custom(date))
                }
            }.present(in: targetWindow)
        case .wake(let id):
            _ = chats.wake(id)
        case .settle(let id):
            if toasts.v2 {
                _ = chats.settle(id, undo: toasts, in: targetWindow, message: ChatTriageStrings.settledChat)
            } else {
                _ = chats.settle(id)
            }
        case .reopen(let id):
            _ = chats.reopen(id)
        case .toggleNeverSettle(let id):
            _ = chats.toggleNeverSettle(id)
        default:
            break
        }
    }

    /// Enriches a `.priorityChat(id)` context menu with native Snooze presets submenu, Wake Now,
    /// Mark Done / Reopen, and per-chat Never Auto-Settle checkmark toggle.
    public static func enrichPriorityChatMenu(
        _ menu: NSMenu,
        id: String,
        snoozeActionID: ActionID,
        chats: AgentPriorityChats = .app,
        window: NSWindow?
    ) {
        let now = Date()
        let isSnoozed = chats.isSnoozed(id, now: now)
        let isSettled = chats.isSettled(id)

        if let snoozeIdx = menu.items.firstIndex(where: { ActionRegistry.menuRun(of: $0)?.id == snoozeActionID }) {
            menu.removeItem(at: snoozeIdx)
            menu.insertItem(makeSnoozeSubmenuItem(id: id, chats: chats, now: now, window: window), at: snoozeIdx)
        } else if !isSettled && !chats.isArchived(id) {
            let insertAt = min(menu.items.count, menu.items.firstIndex(where: { ActionRegistry.isCustomizeItem($0) }) ?? menu.items.count)
            menu.insertItem(makeSnoozeSubmenuItem(id: id, chats: chats, now: now, window: window), at: insertAt)
        }

        if isSnoozed {
            let wakeItem = menuActionItem(title: ChatTriageStrings.wakeNow, symbol: "sun.max") {
                performTriage(.wake(id), chats: chats, window: window)
            }
            menu.insertItem(wakeItem, at: 0)
            menu.insertItem(.separator(), at: 1)
        }

        let insertBeforeCustomize = menu.items.firstIndex(where: { ActionRegistry.isCustomizeItem($0) }) ?? menu.items.count
        var extra: [NSMenuItem] = []
        if isSettled {
            extra.append(menuActionItem(title: ChatTriageStrings.reopenChat, symbol: "arrow.uturn.backward") {
                performTriage(.reopen(id), chats: chats, window: window)
            })
        } else if !chats.isArchived(id) {
            extra.append(menuActionItem(title: ChatTriageStrings.markDone, symbol: "checkmark.circle") {
                performTriage(.settle(id), chats: chats, window: window)
            })
        }
        let neverItem = menuActionItem(title: ChatTriageStrings.neverAutoSettle, symbol: nil) {
            performTriage(.toggleNeverSettle(id), chats: chats, window: window)
        }
        neverItem.state = chats.isNeverSettle(id) ? .on : .off
        extra.append(neverItem)

        if !extra.isEmpty {
            var pos = insertBeforeCustomize
            if pos > 0, !menu.items[pos - 1].isSeparatorItem {
                menu.insertItem(.separator(), at: pos)
                pos += 1
            }
            for item in extra {
                menu.insertItem(item, at: pos)
                pos += 1
            }
        }
    }

    /// Command Palette provider exposing Snooze presets, Custom Snooze, Wake, Settle, Reopen, and
    /// Never Auto-Settle for the focused chat and all Priority/Snoozed/Done chats.
    public static func paletteProvider(
        chats: AgentPriorityChats = .app,
        focusedSession: @escaping @MainActor () -> String?,
        activeWindow: @escaping @MainActor () -> NSWindow?
    ) -> AsyncPaletteProvider {
        AsyncPaletteProvider(id: paletteProviderID, showsItemsForEmptyQuery: false) {
            let now = Date()
            let section = RegistryPaletteProvider.section(for: .sidebar)
            var items: [PaletteItem] = []

            if let focusedID = focusedSession(), let lane = chats.lane(focusedID) {
                items += focusedItems(id: focusedID, title: lane.title, chats: chats, now: now, section: section, activeWindow: activeWindow)
            }

            for entry in chats.entries(now: now) {
                let id = entry.id, title = entry.title
                items.append(PaletteItem(
                    id: "chatTriage.settle.\(id)",
                    title: "\(ChatTriageStrings.markDone): \(title)",
                    subtitle: entry.project,
                    symbol: "checkmark.circle",
                    section: section,
                    keywords: ["settle", "done", "complete", "finish", "chat", title],
                    primary: PaletteCommand(id: "settle", title: ChatTriageStrings.markDone, symbol: "checkmark.circle", effect: .perform {
                        performTriage(.settle(id), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.settle"
                ))
                items.append(PaletteItem(
                    id: "chatTriage.snooze.1h.\(id)",
                    title: "\(ChatTriageStrings.snoozeMenuTitle) (1h): \(title)",
                    subtitle: entry.project,
                    symbol: "moon.zzz",
                    section: section,
                    keywords: ["snooze", "hide", "later", "1h", "hour", "chat", title],
                    primary: PaletteCommand(id: "snooze", title: ChatTriageStrings.snoozeMenuTitle, symbol: "moon.zzz", effect: .perform {
                        performTriage(.snoozeChoice(id, .oneHour), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.snooze"
                ))
                items.append(PaletteItem(
                    id: "chatTriage.snooze.needed.\(id)",
                    title: "\(ChatTriageStrings.snoozeMenuTitle) (\(SnoozeChoice.untilNeeded.menuTitle)): \(title)",
                    subtitle: entry.project,
                    symbol: "moon.zzz",
                    section: section,
                    keywords: ["snooze", "until needed", "agent needs", "chat", title],
                    primary: PaletteCommand(id: "snooze", title: ChatTriageStrings.snoozeMenuTitle, symbol: "moon.zzz", effect: .perform {
                        performTriage(.snoozeChoice(id, .untilNeeded), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.snooze.needed"
                ))
                items.append(PaletteItem(
                    id: "chatTriage.snooze.custom.\(id)",
                    title: "\(ChatTriageStrings.snoozeMenuTitle) (\(SnoozeChoice.customMenuTitle)): \(title)",
                    subtitle: entry.project,
                    symbol: "calendar.badge.clock",
                    section: section,
                    keywords: ["snooze", "custom", "date", "time", "duration", "chat", title],
                    primary: PaletteCommand(id: "snoozeCustom", title: ChatTriageStrings.customSnoozeTitle, symbol: "calendar.badge.clock", effect: .perform {
                        performTriage(.snoozeCustom(id), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.snooze.custom"
                ))
                let neverOn = chats.isNeverSettle(id)
                items.append(PaletteItem(
                    id: "chatTriage.neverSettle.\(id)",
                    title: "\(ChatTriageStrings.neverAutoSettle): \(title)",
                    subtitle: neverOn ? ChatTriageStrings.paletteStateOn : ChatTriageStrings.paletteStateOff,
                    symbol: neverOn ? "checkmark.shield" : "shield",
                    section: section,
                    keywords: ["never settle", "auto settle", "keep", "chat", title],
                    primary: PaletteCommand(id: "neverSettle", title: ChatTriageStrings.neverAutoSettle, symbol: "shield", effect: .perform {
                        performTriage(.toggleNeverSettle(id), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.neverSettle"
                ))
            }

            for snoozed in chats.snoozedEntries(now: now) {
                let id = snoozed.id
                let label = SnoozeChoice.compactWakeLabel(until: snoozed.until, untilNeeded: snoozed.untilNeeded, now: now)
                items.append(PaletteItem(
                    id: "chatTriage.wake.\(id)",
                    title: "\(ChatTriageStrings.wakeNow): \(snoozed.title)",
                    subtitle: label,
                    symbol: "sun.max",
                    section: section,
                    keywords: ["wake", "unsnooze", "snoozed", "chat", snoozed.title],
                    primary: PaletteCommand(id: "wake", title: ChatTriageStrings.wakeNow, symbol: "sun.max", effect: .perform {
                        performTriage(.wake(id), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.wake"
                ))
            }

            for done in chats.doneEntries(limit: 40) {
                let id = done.id
                items.append(PaletteItem(
                    id: "chatTriage.reopen.\(id)",
                    title: "\(ChatTriageStrings.reopenChat): \(done.title)",
                    subtitle: done.project,
                    symbol: "arrow.uturn.backward",
                    section: section,
                    keywords: ["reopen", "unsettle", "done", "settled", "chat", done.title],
                    primary: PaletteCommand(id: "reopen", title: ChatTriageStrings.reopenChat, symbol: "arrow.uturn.backward", effect: .perform {
                        performTriage(.reopen(id), chats: chats, window: activeWindow())
                    }),
                    frecencyKey: "chatTriage.reopen"
                ))
            }

            return items
        }
    }

    private static func focusedItems(
        id: String,
        title: String,
        chats: AgentPriorityChats,
        now: Date,
        section: PaletteSection,
        activeWindow: @escaping @MainActor () -> NSWindow?
    ) -> [PaletteItem] {
        var items: [PaletteItem] = []
        if chats.isSnoozed(id, now: now) {
            items.append(PaletteItem(
                id: "chatTriage.focused.wake",
                title: ChatTriageStrings.paletteWakeCurrent,
                subtitle: title,
                symbol: "sun.max",
                section: section,
                keywords: ["wake", "unsnooze", "current", "chat"],
                primary: PaletteCommand(id: "wake", title: ChatTriageStrings.wakeNow, symbol: "sun.max", effect: .perform {
                    performTriage(.wake(id), chats: chats, window: activeWindow())
                }),
                rankBias: 20
            ))
        } else {
            for choice in SnoozeChoice.menuChoices(now: now) {
                let hint = choice.menuHint(now: now)
                items.append(PaletteItem(
                    id: "chatTriage.focused.snooze.\(choice.menuTitle)",
                    title: ChatTriageStrings.paletteSnoozeCurrent(choice.menuTitle),
                    subtitle: hint ?? title,
                    symbol: "moon.zzz",
                    section: section,
                    keywords: ["snooze", "current", "chat", choice.menuTitle],
                    primary: PaletteCommand(id: "snooze", title: choice.menuTitle, symbol: "moon.zzz", effect: .perform {
                        performTriage(.snoozeChoice(id, choice), chats: chats, window: activeWindow())
                    }),
                    rankBias: 15
                ))
            }
            items.append(PaletteItem(
                id: "chatTriage.focused.snooze.custom",
                title: ChatTriageStrings.paletteSnoozeCurrentCustom,
                subtitle: title,
                symbol: "calendar.badge.clock",
                section: section,
                keywords: ["snooze", "custom", "current", "chat"],
                primary: PaletteCommand(id: "snoozeCustom", title: ChatTriageStrings.customSnoozeTitle, symbol: "calendar.badge.clock", effect: .perform {
                    performTriage(.snoozeCustom(id), chats: chats, window: activeWindow())
                }),
                rankBias: 15
            ))
        }
        if chats.isSettled(id) {
            items.append(PaletteItem(
                id: "chatTriage.focused.reopen",
                title: ChatTriageStrings.paletteReopenCurrent,
                subtitle: title,
                symbol: "arrow.uturn.backward",
                section: section,
                keywords: ["reopen", "unsettle", "done", "current", "chat"],
                primary: PaletteCommand(id: "reopen", title: ChatTriageStrings.reopenChat, symbol: "arrow.uturn.backward", effect: .perform {
                    performTriage(.reopen(id), chats: chats, window: activeWindow())
                }),
                rankBias: 20
            ))
        } else {
            items.append(PaletteItem(
                id: "chatTriage.focused.settle",
                title: ChatTriageStrings.paletteSettleCurrent,
                subtitle: title,
                symbol: "checkmark.circle",
                section: section,
                keywords: ["settle", "done", "complete", "current", "chat"],
                primary: PaletteCommand(id: "settle", title: ChatTriageStrings.markDone, symbol: "checkmark.circle", effect: .perform {
                    performTriage(.settle(id), chats: chats, window: activeWindow())
                }),
                rankBias: 20
            ))
        }
        return items
    }

    private static func makeSnoozeSubmenuItem(id: String, chats: AgentPriorityChats, now: Date, window: NSWindow?) -> NSMenuItem {
        let root = NSMenuItem(title: ChatTriageStrings.snoozeMenuTitle, action: nil, keyEquivalent: "")
        root.image = NSImage.menuSymbol("moon.zzz")
        let sub = NSMenu(title: ChatTriageStrings.snoozeMenuTitle)
        for choice in SnoozeChoice.menuChoices(now: now) {
            let hint = choice.menuHint(now: now)
            let label = hint.map { "\(choice.menuTitle)  \($0)" } ?? choice.menuTitle
            sub.addItem(menuActionItem(title: label, symbol: nil) {
                performTriage(.snoozeChoice(id, choice), chats: chats, window: window)
            })
        }
        sub.addItem(.separator())
        sub.addItem(menuActionItem(title: SnoozeChoice.customMenuTitle, symbol: "calendar.badge.clock") {
            performTriage(.snoozeCustom(id), chats: chats, window: window)
        })
        root.submenu = sub
        return root
    }

    private static func menuActionItem(title: String, symbol: String?, run: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = TriageMenuClosureTarget(run: run)
        let item = NSMenuItem(title: title, action: #selector(TriageMenuClosureTarget.invoke), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        if let symbol { item.image = NSImage.menuSymbol(symbol) }
        return item
    }
}

@MainActor
private final class TriageMenuClosureTarget: NSObject {
    private let run: @MainActor () -> Void
    init(run: @escaping @MainActor () -> Void) { self.run = run }
    @objc func invoke() { run() }
}
