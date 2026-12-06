public import AppKit
public import CmuxNextActions
public import CmuxNextDesign
public import CmuxNextSidebar
import Foundation

extension ChatTriageActions {
    public static let triageArgument = "triage"

    /// Runs a registered `sidebar.priority.snooze` invocation, honoring an optional `triage` argument from menus.
    public static func runSnoozeInvocation(
        _ invocation: ActionInvocation,
        chat: String?,
        chats: AgentPriorityChats,
        window: NSWindow?,
        toasts: CmuxToastCenter
    ) -> Bool {
        guard let id = chat else { return false }
        if let token = invocation.arguments[triageArgument]?.stringValue,
           let action = triageAction(for: id, token: token) {
            performTriage(action, chats: chats, window: window, toasts: toasts)
            return true
        }
        return chats.snooze(id)
    }

    public static func triageAction(for id: String, token: String) -> SidebarPriorityAction? {
        switch token {
        case "snooze:oneHour": .snoozeChoice(id, .oneHour)
        case "snooze:tonight": .snoozeChoice(id, .tonight)
        case "snooze:tomorrow": .snoozeChoice(id, .tomorrow)
        case "snooze:nextWeek": .snoozeChoice(id, .nextWeek)
        case "snooze:untilNeeded": .snoozeChoice(id, .untilNeeded)
        case "snooze:custom": .snoozeCustom(id)
        case "wake": .wake(id)
        case "settle": .settle(id)
        case "reopen": .reopen(id)
        case "toggleNeverSettle": .toggleNeverSettle(id)
        default: nil
        }
    }

    private static func token(for choice: SnoozeChoice) -> String {
        switch choice {
        case .oneHour: "snooze:oneHour"
        case .tonight: "snooze:tonight"
        case .tomorrow: "snooze:tomorrow"
        case .nextWeek: "snooze:nextWeek"
        case .untilNeeded: "snooze:untilNeeded"
        case .custom: "snooze:custom"
        }
    }

    /// Enriches a `.priorityChat(id)` context menu with native ActionRegistry-backed Snooze presets submenu,
    /// Wake Now, Mark Done / Reopen, and per-chat Never Auto-Settle checkmark toggle.
    public static func enrichPriorityChatMenu(
        _ menu: NSMenu,
        id: String,
        registry: ActionRegistry,
        snoozeActionID: ActionID,
        target: ActionTargetRef,
        chats: AgentPriorityChats = .app
    ) {
        let now = Date()
        let isSnoozed = chats.isSnoozed(id, now: now)
        let isSettled = chats.isSettled(id)

        if let snoozeSubmenu = makeSnoozeSubmenuItem(registry: registry, snoozeActionID: snoozeActionID, target: target, now: now) {
            if let snoozeIdx = menu.items.firstIndex(where: { ActionRegistry.menuRun(of: $0)?.id == snoozeActionID }) {
                menu.removeItem(at: snoozeIdx)
                menu.insertItem(snoozeSubmenu, at: snoozeIdx)
            } else if !isSettled && !chats.isArchived(id) {
                let insertAt = min(menu.items.count, menu.items.firstIndex(where: { ActionRegistry.isCustomizeItem($0) }) ?? menu.items.count)
                menu.insertItem(snoozeSubmenu, at: insertAt)
            }
        }

        if isSnoozed, let wakeItem = menuActionItem(registry: registry, actionID: snoozeActionID, target: target,
                                                    title: ChatTriageStrings.wakeNow, symbol: "sun.max", token: "wake") {
            menu.insertItem(wakeItem, at: 0)
            menu.insertItem(.separator(), at: 1)
        }

        let insertBeforeCustomize = menu.items.firstIndex(where: { ActionRegistry.isCustomizeItem($0) }) ?? menu.items.count
        var extra: [NSMenuItem] = []
        if isSettled {
            if let item = menuActionItem(registry: registry, actionID: snoozeActionID, target: target,
                                         title: ChatTriageStrings.reopenChat, symbol: "arrow.uturn.backward", token: "reopen") {
                extra.append(item)
            }
        } else if !chats.isArchived(id) {
            if let item = menuActionItem(registry: registry, actionID: snoozeActionID, target: target,
                                         title: ChatTriageStrings.markDone, symbol: "checkmark.circle", token: "settle") {
                extra.append(item)
            }
        }
        if let neverItem = menuActionItem(registry: registry, actionID: snoozeActionID, target: target,
                                          title: ChatTriageStrings.neverAutoSettle, symbol: nil, token: "toggleNeverSettle") {
            neverItem.state = chats.isNeverSettle(id) ? .on : .off
            extra.append(neverItem)
        }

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

    private static func makeSnoozeSubmenuItem(
        registry: ActionRegistry,
        snoozeActionID: ActionID,
        target: ActionTargetRef,
        now: Date
    ) -> NSMenuItem? {
        let root = NSMenuItem(title: ChatTriageStrings.snoozeMenuTitle, action: nil, keyEquivalent: "")
        root.tag = SidebarPrioritySnoozeMenuTag.submenu
        root.image = NSImage.menuSymbol("moon.zzz")
        let sub = NSMenu(title: ChatTriageStrings.snoozeMenuTitle)
        for choice in SnoozeChoice.menuChoices(now: now) {
            let hint = choice.menuHint(now: now)
            let label = hint.map { "\(choice.menuTitle)  \($0)" } ?? choice.menuTitle
            if let item = menuActionItem(registry: registry, actionID: snoozeActionID, target: target,
                                         title: label, symbol: nil, token: token(for: choice)) {
                sub.addItem(item)
            }
        }
        if !sub.items.isEmpty { sub.addItem(.separator()) }
        if let custom = menuActionItem(registry: registry, actionID: snoozeActionID, target: target,
                                       title: SnoozeChoice.customMenuTitle, symbol: "calendar.badge.clock", token: "snooze:custom") {
            sub.addItem(custom)
        }
        guard !sub.items.isEmpty else { return nil }
        root.submenu = sub
        return root
    }

    private static func menuActionItem(
        registry: ActionRegistry,
        actionID: ActionID,
        target: ActionTargetRef,
        title: String,
        symbol: String?,
        token: String
    ) -> NSMenuItem? {
        guard let item = registry.makeMenuItem(for: actionID) else { return nil }
        item.title = title
        item.keyEquivalent = ""
        item.keyEquivalentModifierMask = []
        item.representedObject = ActionMenuPayload(id: registry.canonicalID(for: actionID), target: target,
                                                   arguments: [triageArgument: .string(token)])
        if let symbol { item.image = NSImage.menuSymbol(symbol) }
        return item
    }
}
