import AppKit
import CmuxNextActions
import CmuxNextDaemon

package enum StudioSplit { case up, down, left, right }

struct StudioPosition {
    var w: Int
    var p: Int
    var t: Int
}

extension StudioDevice {
    func position(_ id: String) -> StudioPosition? {
        for (w, work) in layout.works.enumerated() {
            for (p, pane) in work.panes.enumerated() {
                if let t = pane.tabs.firstIndex(where: { $0.id == id }) { return StudioPosition(w: w, p: p, t: t) }
            }
        }
        return nil
    }

    func tab(_ id: String) -> StudioTab? {
        guard let i = position(id) else { return nil }
        return layout.works[i.w].panes[i.p].tabs[i.t]
    }

    func update(_ id: String, _ edit: (inout StudioTab) -> Void) {
        guard let i = position(id) else { return }
        edit(&layout.works[i.w].panes[i.p].tabs[i.t])
        persist()
    }

    func title(_ tab: StudioTab) -> String {
        if !tab.label.isEmpty { return tab.label }
        switch tab.kind {
        case .terminal: return foreground[tab.id] ?? "Terminal"
        case .chat: return history.threads[tab.id]?.title ?? (tab.sent ? tab.agent.title : "New Chat")
        case .browser: return tab.address.isEmpty ? "Preview" : tab.address
        }
    }

    package func usesCloudForNewWorkspace(in window: String?) -> Bool {
        guard let host, host.workspaceDeviceEnabled, let target = host.deviceWindow(window),
              !target.incognito else { return false }
        return target.cloud || (target.local && layout.preferences.preferCloud == true)
    }

    var acceptsWorkspace: Bool {
        link != .missing && link != .unpaired && link != .recovery && host?.workspaceDeviceEnabled == true
    }

    @discardableResult
    package func create(in window: String? = nil, mode requested: StudioMode? = nil, timestamp: Double? = nil,
                        focus: Bool = true, name: String = "", agent: StudioAgent? = nil,
                        template: String? = nil) -> String? {
        guard let host, host.workspaceDeviceEnabled else { return nil }
        guard acceptsWorkspace else { host.refuseDeviceAction(detail); return nil }
        let target = host.deviceWindow(window)
        guard target?.incognito != true else {
            host.refuseDeviceAction("Open a regular window to use your cloud pool.")
            return nil
        }
        let spec = StudioCreation(layout.preferences, mode: requested, name: name, agent: agent, template: template)
        let mode = spec.mode
        let gesture = launches.begin(timestamp: timestamp)
        let activate = focus && ActionRunScope.viewChangeAllowed()
        let wantsOffer = mode != .chat && activate && spec.template == layout.preferences.template
        let offer = wantsOffer ? takeOffer() : nil
        let seat = wantsOffer ? claimSpare(offer, mode: mode) : nil
        var item = seat?.item ?? spec.workspace(id: offer?.work ?? StudioKey.make(), shell: offer?.tab ?? StudioKey.make())
        item.title = spec.name
        if let shell = item.panes.last?.tabs.first, shell.kind == .terminal {
            if let offer { offersUsed[shell.id] = offer }
            if activate { gestures[shell.id] = gesture }
        }
        let index = target.flatMap { s in layout.works.firstIndex { $0.key == s.workspace } }.map { $0 + 1 } ?? layout.works.count
        layout.works.insert(item, at: index)
        if let seat, let terminal = terminals[seat.offer.tab] { mount(terminal) }
        reveal(item, in: target, reserved: seat, focus: activate)
        prepareNextShell()
        sample(mode == .chat ? "newChatDispatch" : "newShellDispatch", (ProcessInfo.processInfo.systemUptime - gesture.began) * 1000)
        warm()
        return item.key
    }

    /// Reserve the destination before publishing the store change. Selection and
    /// focus are finished in this event, never in the network completion.
    func reveal(_ item: StudioWork, in target: StudioWindow?, reserved: StudioSpare? = nil, focus: Bool = true) {
        let terminal = item.panes.first?.tabs.first?.kind == .terminal
        let origin = ActionRunScope.current?.origin ?? (focus ? .user : .cli)
        ActionRunScope.carrying(ActionRunScope(origin: origin, allowsViewChange: focus)) {
            host?.showDeviceWorkspace(item.key, in: target?.id, focus: focus, terminal: terminal) {
                self.publish(adopting: reserved?.model)
            }
        }
        if let reserved { host?.releaseDeviceWorkspace(reserved.model) }
    }

    package func add(_ kind: StudioKind, in pane: String, split: StudioSplit? = nil, url: String? = nil) {
        guard acceptsWorkspace,
              let w = layout.works.firstIndex(where: { $0.panes.contains { $0.key == pane } }),
              let p = layout.works[w].panes.firstIndex(where: { $0.key == pane }) else { return }
        var tab = StudioTab(kind, agent: layout.preferences.agent)
        if let url { tab.address = url }
        if kind == .terminal { gestures[tab.id] = launches.begin(timestamp: nil) }
        var target = pane
        if let split {
            guard layout.works[w].panes.count < 64 else { host?.refuseDeviceAction("Open another tab in this workspace."); return }
            let before = split == .left || split == .up
            let idx = before ? p : p + 1
            let next = StudioPane(tab, down: layout.works[w].panes[p].down)
            layout.works[w].panes.insert(next, at: idx)
            layout.works[w].panes[p].down = split == .up || split == .down
            layout.works[w].focused = next.id
            target = next.key
        } else {
            let selection = layout.works[w].panes[p].selection
            let after = layout.works[w].panes[p].tabs.firstIndex { $0.id == selection }
            let i = after.map { $0 + 1 } ?? layout.works[w].panes[p].tabs.count
            layout.works[w].panes[p].tabs.insert(tab, at: i)
            layout.works[w].panes[p].selection = tab.id
            layout.works[w].focused = layout.works[w].panes[p].id
        }
        publish()
        if ActionRunScope.viewChangeAllowed() { host?.showDeviceTab(tab.key, in: target, workspace: nil) }
        warm()
    }

    package func selected(_ key: String, focused: Bool) {
        guard let id = StudioKey.id(key), let i = position(id) else { return }
        if layout.works[i.w].panes[i.p].selection != id {
            layout.works[i.w].panes[i.p].selection = id
            persist()
        }
        if focused, layout.works[i.w].focused != layout.works[i.w].panes[i.p].id {
            layout.works[i.w].focused = layout.works[i.w].panes[i.p].id
            persist()
        }
    }

    package func rename(workspace key: String, to value: String) {
        guard let w = layout.works.firstIndex(where: { $0.key == key }) else { return }
        let name = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        layout.works[w].title = name
        let item = layout.works[w]
        publish()
        if online, !item.name.isEmpty, !name.isEmpty {
            request("renameWork", work: item.id, fields: ["text":name])
        }
    }

    package func rename(tab key: String, to name: String) {
        guard let id = StudioKey.id(key), let i = position(id), let tab = tab(id) else { return }
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        update(id) { $0.label = title }
        publish()
        if online, tab.kind == .chat, tab.sent, !title.isEmpty {
            request("rename", work: layout.works[i.w].id, tab: id, fields: ["text":title])
        }
    }

    package func closeHiddenTab(_ key: String) {
        guard let id = StudioKey.id(key), position(id) != nil else { return }
        dismiss([key])
    }

    package func closeWorkspace(_ key: String) {
        guard let workspace = layout.works.first(where: { $0.key == key }) else { return }
        let tabs = workspace.panes.flatMap { $0.tabs.map(\.key) }
        dismiss(Set(tabs))
    }

    @discardableResult
    package func close(tabs: [String]) -> Bool {
        guard !tabs.isEmpty, tabs.allSatisfy({ StudioKey.id($0).flatMap(position) != nil }) else { return false }
        dismiss(Set(tabs))
        return true
    }

    private func dismiss(_ keys: Set<String>) {
        let ids = Set(keys.compactMap(StudioKey.id))
        for id in ids where stagedTurns[id] != nil { returnToDraft(id) }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let current = host?.deviceWindow(nil)?.workspace
        var next: StudioPane?
        var removed = Set<String>()
        let affected = Set(ids.compactMap { id in position(id).map { layout.works[$0.w].key } })
        for key in affected {
            let window = host?.deviceWindowID(for: key)
            guard let closed = layout.close(ids, in: key, window: window, at: now), let token = closed.token else { continue }
            let remaining = layout.works.first { $0.key == key }
            if remaining == nil { removed.insert(key) }
            host?.didCloseDeviceTabs(Set(closed.tabs.map { "tab_" + $0 }), workspace: key, window: window,
                                     token: token, entire: remaining == nil)
            for id in closed.tabs {
                offersUsed[id] = nil
                gestures[id] = nil
                foreground[id] = nil
                pages.removeValue(forKey: id)?.shutdown()
                history.forget(id)
                if terminals[id] != nil { host?.releaseDeviceTerminal("tab_" + id) }
            }
            if current == key, let remaining { next = remaining.panes.first { $0.id == remaining.focused } }
        }
        publish()
        host?.refreshDeviceWindows(closed: removed)
        if let next { host?.showDeviceTab("tab_" + next.selection, in: next.key, workspace: nil) }
    }

    package func reopenLatest(in window: String?, after time: UInt64?) -> Bool {
        guard let record = layout.closed.last(where: {
            (window == nil || $0.window == window) && ($0.at ?? 0) >= (time ?? 0)
        }), let token = record.token else { return false }
        return reopen(token: token)
    }

    @discardableResult
    package func reopen(token: String, selecting id: String? = nil) -> Bool {
        guard let host, host.workspaceDeviceEnabled, host.deviceWindow(nil)?.incognito != true,
              let result = layout.reopen(token: token, selecting: id) else { return false }
        if result.inserted {
            reveal(result.item, in: host.deviceWindow(nil))
        } else {
            publish()
            host.showDeviceTab(result.tab, in: result.pane, workspace: result.item.key)
        }
        return true
    }

    package func tabIDs(in key: String) -> [String] {
        layout.works.first { $0.key == key }?.panes.flatMap { $0.tabs.map(\.key) } ?? []
    }

    package func setPinned(_ key: String, pinned: Bool) {
        guard acceptsWorkspace, let id = StudioKey.id(key), let tab = tab(id), tab.pinned != pinned else { return }
        update(id) { $0.pinned = pinned }
        publish()
    }
}
