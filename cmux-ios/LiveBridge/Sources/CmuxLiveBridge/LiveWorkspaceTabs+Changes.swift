import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// The changes a person makes to a workspace's tabs, over the old per-Mac backend
/// (`MultiMacWorkspaceBackend`: `createTab`, `closeTab`, `renameTab`, `moveTab`, `setTabPinned`,
/// `duplicateTab`, `editTabGroup`, `runningPrograms`) and the old store's tab edits
/// (`AppStore.renameTab`, `updateTab`, `moveTab`, `insertTab`, `removeTab`).
///
/// Each change edits the store's copy and reads it into `tabs` before its first suspension, then
/// asks the Mac; a refusal puts the store's copy back and throws the one line to show
/// (`WorkspaceTabNotice`). A new tab is the exception: nothing is added before the Mac lists it.
extension LiveWorkspaceTabs {
    /// The old workspace id the store's tab edits take.
    private var oldID: String? { old?.id }

    /// The workspace and its backend, or the line that says the Mac is not connected.
    private func ready(_ action: WorkspaceTabNotice.Action) throws(UserFacingError) -> (OldWorkspace, MultiMacWorkspaceBackend) {
        guard let backend, let old else {
            throw WorkspaceTabNotice(action: action, macName: macName, reason: "not connected").error
        }
        return (old, backend)
    }

    /// The line a refusal shows: the Mac's own sentence when it wrote one for the person, else
    /// the port's wording for the action.
    private func notice(_ action: WorkspaceTabNotice.Action, _ error: any Error) -> UserFacingError {
        if let refusal = error as? WorkspaceCreationError, refusal.isForPerson {
            return UserFacingError(title: refusal.message, isRetryable: false)
        }
        return WorkspaceTabNotice(action: action, macName: macName, reason: OldErrorWords.message(error)).error
    }

    /// The tab as the store lists it, added there when the Mac's answer came before its list.
    private func listed(_ made: OldWorkspaceTab, after index: Int?) -> WorkspaceTab {
        if let oldID, old?.tabs.contains(where: { $0.id == made.id }) != true {
            if let index, let count = old?.tabs.count, index + 1 <= count {
                store.insertTab(made, at: index + 1, in: oldID)
            } else {
                store.appendTab(made, to: oldID)
            }
        }
        refresh()
        return tabs.first { $0.id == made.id } ?? WorkspaceMapping.tab(made)
    }

    func create(_ kind: WorkspaceTab.Kind, inGroup group: WorkspaceTabGroup.ID?) async throws(UserFacingError) -> WorkspaceTab {
        let (old, backend) = try ready(.open(kind))
        let member = group.flatMap { id in old.tabs.first { $0.group?.id == id } }
        do {
            // New Tab in Group is the Mac's own for a terminal (a terminal in the group's pane, then
            // into the group); another kind is opened, then added to the group.
            if kind == .terminal, let member {
                return listed(try await backend.newTabInGroup(of: member, in: old), after: nil)
            }
            let start: NewTabKind = switch kind {
            case .terminal: .terminal
            case .browser: .browser
            case .agentChat: .agent(.macDefault)
            }
            let made = try await backend.createTab(start, in: old)
            let tab = listed(made, after: nil)
            if let group, let ref = member?.group, let oldID = self.old?.id {
                let before = store.updateTab(made.id, in: oldID) { $0.group = ref }
                refresh()
                do {
                    try await backend.editTabGroup(.add(group: group), tab: made, in: self.old ?? old)
                } catch {
                    // The tab is open; only its place in the group was refused.
                    if let before { store.updateTab(made.id, in: oldID) { $0.group = before.group } }
                    refresh()
                }
                return tabs.first { $0.id == made.id } ?? tab
            }
            return tab
        } catch {
            throw notice(.open(kind), error)
        }
    }

    func close(_ ids: [WorkspaceTab.ID]) async throws(UserFacingError) {
        guard !ids.isEmpty else { return }
        let (old, backend) = try ready(.close(title: "the tab"))
        // Gone here at once, each remembered with its place for a refusal.
        var removed: [(tab: OldWorkspaceTab, index: Int)] = []
        let selectedIndex = shown.firstIndex { $0.id == selectedTabID }
        for id in ids {
            guard let now = self.old, let index = now.tabs.firstIndex(where: { $0.id == id }) else { continue }
            removed.append((now.tabs[index], index))
            closedHere.insert(id)
            _ = store.removeTab(id, from: old.id)
        }
        if let selected = selectedTabID, ids.contains(selected) {
            // The neighbour of the tab that went: the one that took its place, else the one before.
            let left = shown.filter { !ids.contains($0.id) }
            choose(left.isEmpty ? nil : left[min(selectedIndex.map { index in shown[..<index].count(where: { !ids.contains($0.id) }) } ?? 0, left.count - 1)].id)
        }
        refresh()
        for (done, entry) in removed.enumerated() {
            do {
                try await backend.closeTab(entry.tab, in: self.old ?? old)
            } catch {
                // This one and the ones not asked yet come back, each at its old place.
                for entry in removed[done...].reversed() {
                    closedHere.remove(entry.tab.id)
                    if self.old?.tabs.contains(where: { $0.id == entry.tab.id }) != true {
                        store.insertTab(entry.tab, at: entry.index, in: old.id)
                    }
                }
                refresh()
                throw notice(.close(title: entry.tab.title), error)
            }
        }
    }

    func runningPrograms(in ids: [WorkspaceTab.ID]) async -> [String] {
        guard let backend, let old else { return [] }
        let asked = ids.compactMap { id in old.tabs.first { $0.id == id && $0.kind == .terminal } }
        guard !asked.isEmpty else { return [] }
        // What was read in the last few seconds answers at once (the old source's program cache).
        let now = ContinuousClock.now
        let fresh = asked.compactMap { tab in programs[tab.id].flatMap { now - $0.at <= .seconds(5) ? $0.names : nil } }
        if fresh.count == asked.count { return Array(Set(fresh.joined())).sorted() }
        // The Mac's answer; a terminal that does not answer in time counts as idle there.
        let names = await backend.runningPrograms(of: asked, in: old)
        if asked.count == 1 { programs[asked[0].id] = (names, ContinuousClock.now) }
        return names
    }

    func rename(_ id: WorkspaceTab.ID, to title: String) async throws(UserFacingError) {
        let (old, backend) = try ready(.rename(title: "the tab"))
        guard let tab = old.tabs.first(where: { $0.id == id }) else { return }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != tab.title else { return }
        let previous = store.renameTab(id, in: old.id, to: name)
        refresh()
        do {
            try await backend.renameTab(tab, in: old, to: name)
        } catch {
            if let previous { _ = store.renameTab(id, in: old.id, to: previous) }
            refresh()
            throw notice(.rename(title: tab.title), error)
        }
    }

    func move(_ id: WorkspaceTab.ID, to index: Int) async throws(UserFacingError) {
        let (old, backend) = try ready(.move(title: "the tab"))
        guard !old.tabs.isEmpty, let tab = old.tabs.first(where: { $0.id == id }),
              let from = old.tabs.firstIndex(where: { $0.id == id }) else { return }
        let index = min(max(index, 0), old.tabs.count - 1)
        guard from != index else { return }
        // The Mac moves a tab to the place of the tab it lands on.
        let target = old.tabs[index]
        _ = store.moveTab(id, in: old.id, to: index)
        refresh()
        do {
            try await backend.moveTab(tab, to: target, in: old)
        } catch {
            _ = store.moveTab(id, in: old.id, to: from)
            refresh()
            throw notice(.move(title: tab.title), error)
        }
    }

    func setPinned(_ pinned: Bool, for id: WorkspaceTab.ID) async throws(UserFacingError) {
        let (old, backend) = try ready(.other(verb: pinned ? "pin" : "unpin", title: "the tab"))
        guard let tab = old.tabs.first(where: { $0.id == id }), tab.isPinned != pinned else { return }
        _ = store.updateTab(id, in: old.id) { $0.pinned = pinned }
        refresh()
        do {
            try await backend.setTabPinned(tab, in: old, pinned: pinned)
        } catch {
            _ = store.updateTab(id, in: old.id) { $0.pinned = tab.pinned }
            refresh()
            throw notice(.other(verb: pinned ? "pin" : "unpin", title: tab.title), error)
        }
    }

    func duplicate(_ id: WorkspaceTab.ID) async throws(UserFacingError) -> WorkspaceTab {
        let kind = tabs.first { $0.id == id }?.kind ?? .terminal
        let (old, backend) = try ready(.duplicate(kind))
        guard let tab = old.tabs.first(where: { $0.id == id }) else {
            throw WorkspaceTabNotice(action: .duplicate(kind), macName: macName, reason: "not found").error
        }
        do {
            let made = try await backend.duplicateTab(tab, in: old)
            return listed(made, after: self.old?.tabs.firstIndex { $0.id == id })
        } catch {
            throw notice(.duplicate(kind), error)
        }
    }

    func editGroup(_ edit: WorkspaceTabGroupEdit) async throws(UserFacingError) {
        let action = WorkspaceTabNotice.Action.group(edit.title)
        let (old, backend) = try ready(action)
        func tab(_ id: WorkspaceTab.ID) throws(UserFacingError) -> OldWorkspaceTab {
            guard let tab = old.tabs.first(where: { $0.id == id }) else {
                throw WorkspaceTabNotice(action: action, macName: macName, reason: "not found").error
            }
            return tab
        }
        // The old layer names a group by one of its tabs.
        func member(_ group: WorkspaceTabGroup.ID) throws(UserFacingError) -> OldWorkspaceTab {
            guard let tab = old.tabs.first(where: { $0.group?.id == group }) else {
                throw WorkspaceTabNotice(action: action, macName: macName, reason: "not found").error
            }
            return tab
        }
        let target: OldWorkspaceTab
        let oldEdit: TabGroupEdit
        switch edit {
        case let .create(id): (target, oldEdit) = (try tab(id), .create)
        case let .add(id, to: group): (target, oldEdit) = (try tab(id), .add(group: group))
        case let .remove(id): (target, oldEdit) = (try tab(id), .remove)
        case let .rename(group, to: name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            (target, oldEdit) = (try member(group), .rename(name))
        case let .setColor(group, color): (target, oldEdit) = (try member(group), .setColor(color))
        case let .setIcon(group, icon): (target, oldEdit) = (try member(group), .setIcon(icon))
        case let .setCollapsed(group, collapsed): (target, oldEdit) = (try member(group), .setCollapsed(collapsed))
        case let .setSaved(group, saved): (target, oldEdit) = (try member(group), saved ? .save : .unsave)
        case let .ungroup(group): (target, oldEdit) = (try member(group), .ungroup)
        case let .close(group): (target, oldEdit) = (try member(group), .close)
        }

        // What the edit does to this phone's copy before the Mac lists it.
        let before = old.tabs
        let group = target.group
        func members(_ change: (inout OldWorkspaceTab) -> Void) {
            guard let group else { return }
            for member in before where member.group?.id == group.id { _ = store.updateTab(member.id, in: old.id, change) }
        }
        var closing: [(tab: OldWorkspaceTab, index: Int)] = []
        switch oldEdit {
        case .create:
            let used = Set(before.compactMap { $0.group?.color })
            _ = store.updateTab(target.id, in: old.id) {
                $0.group = OldWorkspaceTab.TabGroupRef(id: "pending-\(target.id)", color: OldWorkspaceTab.TabGroupRef.nextColor(used: used))
            }
        case let .add(group: id):
            let joined = before.first { $0.group?.id == id }?.group ?? OldWorkspaceTab.TabGroupRef(id: id)
            _ = store.updateTab(target.id, in: old.id) { $0.group = joined }
        case .remove:
            _ = store.updateTab(target.id, in: old.id) { $0.group = nil }
        case let .rename(name): members { $0.group?.name = name }
        case let .setColor(color): members { $0.group?.color = color }
        case let .setIcon(icon): members { $0.group?.icon = icon }
        case let .setCollapsed(collapsed): members { $0.group?.isCollapsed = collapsed }
        case .save: members { $0.group?.isSaved = true }
        case .unsave: members { $0.group?.isSaved = false }
        case .ungroup: members { $0.group = nil }
        case .close:
            // Every tab of the group closes; the selection goes to the neighbour of the first.
            let ids = Set(before.filter { $0.group?.id == group?.id && group != nil }.map(\.id))
            let selectedIndex = shown.firstIndex { $0.id == selectedTabID }
            for id in ids {
                guard let now = self.old, let index = now.tabs.firstIndex(where: { $0.id == id }) else { continue }
                closing.append((now.tabs[index], index))
                closedHere.insert(id)
                _ = store.removeTab(id, from: old.id)
            }
            if let selected = selectedTabID, ids.contains(selected) {
                let left = shown.filter { !ids.contains($0.id) }
                choose(left.isEmpty ? nil : left[min(selectedIndex.map { index in shown[..<index].count(where: { !ids.contains($0.id) }) } ?? 0, left.count - 1)].id)
            }
        default:
            break
        }
        refresh()
        do {
            try await backend.editTabGroup(oldEdit, tab: target, in: old)
        } catch {
            for entry in closing.reversed() {
                closedHere.remove(entry.tab.id)
                if self.old?.tabs.contains(where: { $0.id == entry.tab.id }) != true {
                    store.insertTab(entry.tab, at: entry.index, in: old.id)
                }
            }
            for tab in before { _ = store.updateTab(tab.id, in: old.id) { $0.group = tab.group } }
            refresh()
            throw notice(action, error)
        }
    }
}
